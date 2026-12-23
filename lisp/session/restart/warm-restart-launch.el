;;; warm-restart-launch.el --- Launch and supervise the next Romacs process  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Derived from warm-restart.el (a GNU Emacs package for the same hand-off
;; between two Emacs processes) by Thanos Apollo, version 0.4.1.

;;; Commentary:
;; Prepare the replacement process and follow its startup.  The pending
;; image belongs to the server named in the launch plan.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-build)
(require 'warm-restart-image)
(require 'warm-restart-paths)

(defcustom romacs-restart-command nil
  "The program and arguments `romacs-restart' runs, before `--restore IMAGE'.
nil means the environment's ROMACS_RESTART_COMMAND (a launcher that
supervises sessions names itself there), else this executable with this
session's launch flags.  A command given here or there chooses its own
runtime: the variables of `romacs-restart-unset-environment' are removed
from its environment."
  :group 'warm-restart
  :type '(choice (const nil) (repeat string)))

(defcustom romacs-restart-unset-environment
  '("ROMACS_RUNTIME_ROOT" "ROMACS_LISP_DIR" "ROMACS_USAGE_LOG")
  "Variables removed from the environment of an explicit restart command."
  :group 'warm-restart
  :type '(repeat string))

(defvar romacs--restart-flags nil
  "Repeatable launch options kept by the GUI command-line parser.")

(defun romacs-restart--command ()
  "The successor's program and arguments, and whether it chooses its runtime."
  (let ((given (or romacs-restart-command
                   (and-let* ((env (getenv "ROMACS_RESTART_COMMAND"))) (split-string-and-unquote env)))))
    (if given
        (cons (cons (warm-restart-locally (expand-file-name (car given))) (cdr given)) t)
      (cons (cons (expand-file-name invocation-name invocation-directory)
                  romacs--restart-flags)
            nil))))

(defvar romacs-restart-environment nil
  "Entries (NAME=VALUE) given to the successor's environment, after
`romacs-restart-unset-environment' are removed: a restart request's target
build names its runtime here.")

(defvar romacs-server-name)

(defconst romacs-restart--modes '("--loadup" "--gnu-lisp")
  "The flags that say what Lisp a launch runs.")

(defun romacs-restart--launch-flags (flags)
  "FLAGS as a restart passes them.
A server's name a mode: this build's own flags always do (`name_mode' in
cli.rs), and a command the user gave may start an older build, whose
default is no server's."
  (if (and (bound-and-true-p romacs-server-name) (not (cl-intersection flags romacs-restart--modes :test #'equal)))
      (cons "--loadup" flags)
    flags))

(defun romacs-restart--side ()
  "What the next process runs: a plist of its program :exe, its launch
:flags, and its environment: the one :inherited, with :unset removed and
:set (NAME=VALUE) given.  The supervisor's plan, a session's own successor
and the check before either all run this."
  (pcase-let* ((`((,exe . ,flags) . ,own-runtime) (romacs-restart--command)))
    (list :exe exe :flags (romacs-restart--launch-flags flags)
          :set romacs-restart-environment :unset (and own-runtime romacs-restart-unset-environment)
          :inherited (copy-sequence process-environment))))

(defun romacs-restart--side-environment (side)
  "The `process-environment' SIDE runs in."
  (append (plist-get side :set)
          (cl-remove-if (lambda (entry) (member (car (split-string entry "=")) (plist-get side :unset)))
                        (plist-get side :inherited))))

(defun romacs-restart--identity (side)
  "SIDE with the file its program is now: another once it is replaced."
  (let ((file (file-attributes (file-truename (plist-get side :exe)))))
    (list side (file-attribute-file-identifier file) (file-attribute-modification-time file))))

(defvar romacs-restart--checked nil
  "During a restart, the `romacs-restart--identity' it began with.")

(defvar warm-restart--request nil
  "The pending request, a plist, or nil.")

(defvar warm-restart--running nil
  "The request that restarts now, nil when a command does.")

(defun romacs-restart--side-to-launch ()
  "The side a restart starts now, asked just before it does.
Refuse when the request it is for ended, or its build was replaced."
  (let ((side (car romacs-restart--checked)))
    (unless (or (null warm-restart--running) (eq warm-restart--running warm-restart--request))
      (error "The request to restart was cancelled or replaced by another"))
    (unless (equal romacs-restart--checked (romacs-restart--identity side))
      (error "%s was replaced during the restart" (plist-get side :exe)))
    side))

(defun romacs-restart--own-side-p (side)
  "Whether SIDE is this process's own build: its program file, not one that
replaced it since, with this session's flags and runtime."
  (let ((environment (romacs-restart--side-environment side)))
    (and (equal (plist-get side :flags) (romacs-restart--launch-flags romacs--restart-flags))
         (file-equal-p (plist-get side :exe) (romacs-build-running-program))
         (cl-every (lambda (name) (equal (getenv name) (getenv-internal name environment)))
                   '("ROMACS_RUNTIME_ROOT" "ROMACS_LISP_DIR")))))

(defun romacs-restart--start-directory ()
  "The directory the next process starts in."
  (or (bound-and-true-p command-line-default-directory) (expand-file-name "~/")))

(defun romacs-restart--launch-colours ()
  "The entry, in a list, that draws the successor's launch screen in this
session's colours, which its own init sets only later: the background and
the text, the landing's mark and its word (loading/look.rs).  Nil without
one of them."
  (ignore-errors
    (list (concat "ROMACS_LAUNCH_COLOURS="
                  (mapconcat (pcase-lambda (`(,face ,attribute))
                               (apply #'format "#%02x%02x%02x"
                                      (mapcar (lambda (part) (ash part -8))
                                              (color-values (face-attribute face attribute nil 'default)))))
                             '((default :background) (default :foreground)
                               (romacs-landing-mark :foreground) (romacs-landing-word :foreground))
                             " ")))))

(defun romacs-restart--environment-arguments ()
  "systemd-run arguments giving a unit this environment, by name."
  (cl-loop for entry in process-environment
           when (and (string-match "\\`\\([A-Za-z_][A-Za-z0-9_]*\\)=" entry)
                     (not (member (match-string 1 entry) '("INVOCATION_ID" "JOURNAL_STREAM" "NOTIFY_SOCKET"
                                                            "MANAGERPID" "SYSTEMD_EXEC_PID"))))
           collect (concat "--setenv=" (match-string 1 entry))))

(defcustom romacs-restart-deadlines '(:exit 60 :start 180 :ready 300)
  "Seconds a server's restart gives each step: this session's end (then it
is ended), the new session's socket and window, and its init done and
answering within a second (its restore goes on after).  A step past its
deadline rolls the restart back."
  :group 'warm-restart
  :type '(plist :value-type natnum))

(defvar romacs-restart-requester nil
  "The agent session the running restart was asked for by, told its verdict.")

(defun romacs-restart--directory ()
  "Where restarts' plans, records and kept images go."
  (warm-restart-locally
    (expand-file-name "romacs/restarts/" (or (getenv "XDG_STATE_HOME") "~/.local/state"))))

(defun romacs-restart--plan-files (image)
  "The plan of a supervised restart restoring IMAGE, and the copy of IMAGE
kept beside it for a rollback, as the restore consumes it."
  (let ((base (expand-file-name (file-name-base image) (romacs-restart--directory))))
    (list (concat base ".plan.json") (concat base ".image"))))

(defun romacs-restart--withdraw (image)
  "Take back the restart restoring IMAGE: a supervisor that started finds
its plan gone, and leaves this session alone."
  (dolist (file (romacs-restart--plan-files image))
    (ignore-error file-missing (delete-file file))))

(defun romacs-restart--plan (image side server)
  "Write the plan of a supervised restart of server SERVER into SIDE
\=(`romacs-restart--side'), restoring IMAGE; return its file."
  (let* ((dir (romacs-restart--directory))
         (id (file-name-base image))
         (files (romacs-restart--plan-files image)) (file (car files)) (keep (cadr files))
         (set (let ((table (make-hash-table :test #'equal)))
                (dolist (entry (plist-get side :set) table)
                  (when (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" entry)
                    (puthash (match-string 1 entry) (match-string 2 entry) table))))))
    ;; Its files hold a session's text, its paths and its environment.
    (with-file-modes #o700 (make-directory dir t))
    (condition-case nil (add-name-to-file image keep t) (file-error (copy-file image keep t)))
    (with-temp-file file
      (insert (json-serialize
               (list :id id :server server :image (expand-file-name image) :keep keep
                     :record (expand-file-name (concat id ".json") dir)
                     :requester (or romacs-restart-requester :null)
                     :old (list :pid (emacs-pid) :exe (expand-file-name invocation-name invocation-directory)
                                :flags (vconcat romacs--restart-flags))
                     :target (list :exe (plist-get side :exe) :flags (vconcat (plist-get side :flags)) :set set
                                   :unset (vconcat (plist-get side :unset)))
                     :deadlines romacs-restart-deadlines))))
    (set-file-modes file #o600)
    file))

(defun romacs-restart--spawn (image)
  "Start the successor restoring IMAGE, detached from this process.  A
server's successor is the same server, started and judged by a
supervisor (`romacs --restart-supervise PLAN') outside this process's
unit, whose end would end it too; it rolls back to this build when the
successor does not come up, so it keeps this session's environment and
gives the successor's changes to the successor alone.  Another session's
successor starts once this one is gone, its output in the image's .log
file."
  (let* ((side (let ((side (romacs-restart--side-to-launch)))
                 ;; Past the check, which a theme switched since would fail.
                 (plist-put (copy-sequence side) :set (append (romacs-restart--launch-colours) (plist-get side :set) nil))))
         (default-directory (romacs-restart--start-directory))
         (server (bound-and-true-p romacs-server-name))
         (plan (and server (romacs-restart--plan image side server)))
         ;; The supervisor gives the target its own changes.
         (process-environment (if server (plist-get side :inherited) (romacs-restart--side-environment side))))
    (if server (romacs-restart--supervise plan server)
      (romacs-restart--start (cons (plist-get side :exe) (plist-get side :flags))
                             image (concat (file-name-sans-extension image) ".log")))))

(defun romacs-restart--supervise (plan server)
  "Start PLAN's supervisor for server SERVER, this build's own binary,
outside this process's unit."
  (let ((program (expand-file-name invocation-name invocation-directory)))
    (if (and (eq system-type 'gnu/linux) (getenv "INVOCATION_ID"))
        (unless (zerop (apply #'call-process "systemd-run" nil nil nil
                              (append (list "--user" "--quiet" "--collect"
                                            (format "--unit=romacs-restart-%s-%d" server (emacs-pid))
                                            ;; Nor the user manager's launch markers.
                                            (concat "--property=UnsetEnvironment="
                                                    (string-join (romacs--launch-markers) " ")))
                                      (romacs-restart--environment-arguments)
                                      (list "--" program "--restart-supervise" plan))))
          (error "systemd-run could not start the restart's supervisor"))
      (call-process program nil 0 nil "--restart-supervise" plan))))

(defun romacs-restart--summary (record)
  "One line saying how RECORD's restart ended."
  (let* ((plan (gethash "plan" record))
         (phases (gethash "phases" record))
         (seconds (and (> (length phases) 0) (gethash "at" (aref phases (1- (length phases)))))))
    (pcase (gethash "verdict" record)
      ("verified" (format "Romacs restart %s verified: %s, up in %.1f s" (gethash "id" plan)
                          (gethash "exe" (gethash "target" plan)) (or seconds 0)))
      ("rolled-back" (format "Romacs restart %s rolled back to %s: %s" (gethash "id" plan)
                             (gethash "exe" (gethash "old" plan)) (gethash "failed" record)))
      (verdict (format "Romacs restart %s: %s %s" (gethash "id" plan) (or verdict (gethash "state" record))
                       (or (gethash "failed" record "") ""))))))

(defun romacs-restart--start (command image log)
  "Run COMMAND restoring IMAGE once this process is gone, detached, its
output to LOG: the successor of a session that is no server.  Nothing when
IMAGE is gone by then, the restart taken back."
  ;; The VM starts call-process children in their own session.
  (apply #'call-process "/bin/sh" nil 0 nil "-c"
         (concat "while kill -0 \"$1\" 2>/dev/null; do sleep 0.02; done; shift; "
                 "[ -e \"$1\" ] || exit 0; shift; exec \"$@\" >>\"$0\" 2>&1 </dev/null")
         log (number-to-string (emacs-pid)) image (append command (list "--restore" image))))

(defun warm-restart--target (target)
  "The restart command and environment for TARGET: a build directory (its
romacs-vm-gui with its own runtime) or a binary (its runtime its own).
A build finds its Lisp in its runtime root itself, so an older or newer
layout of that tree restarts as well.  TARGET is taken by its true name:
a link to a build (an installer's `current') names the build it points
to now, so the session stays on that build when the link moves, and its
runtime root is spelled as a launcher that resolves the link spells it,
whose worlds it then boots from.  This session's own executable keeps
this session's runtime (ROMACS_RUNTIME_ROOT, ROMACS_LISP_DIR)."
  (warm-restart-locally (warm-restart--local-target target)))

(defun warm-restart--local-target (target)
  "`warm-restart--target' of TARGET, from a local directory."
  (let ((target (directory-file-name (file-truename target))))
    (cond ((file-directory-p target)
           (let ((binary (expand-file-name "romacs-vm-gui" target)))
             (dolist (path (list binary (expand-file-name "etc" target)))
               (unless (file-exists-p path) (user-error "Not a build directory: %s has no %s" target
                                                       (file-name-nondirectory path))))
             (unless (file-executable-p binary) (user-error "%s is not executable" binary))
             (list (cons binary romacs--restart-flags)
                   (concat "ROMACS_RUNTIME_ROOT=" target))))
          ((file-executable-p target)
           (cons (cons target romacs--restart-flags)
                 ;; This session's own executable keeps this session's runtime.
                 (and (file-equal-p target (expand-file-name invocation-name invocation-directory))
                      (cl-loop for var in '("ROMACS_RUNTIME_ROOT" "ROMACS_LISP_DIR")
                               for value = (getenv var)
                               when value collect (concat var "=" value)))))
          (t (user-error "No build at %s" target)))))

(provide 'warm-restart-launch)
;;; warm-restart-launch.el ends here
