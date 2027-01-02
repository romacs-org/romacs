;;; romacs-problems-check.el --- Schedule checks and accept their reports  -*- lexical-binding: t; -*-
;; Copyright (C) 2003-2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Decides when a buffer is checked, starts its checkers and accepts their
;; reports.  A reply from a removed checker or an older run is dropped.
;; Adapted from GNU flymake.el.

;;; Code:

(require 'romacs-problems)
(require 'warnings)

(declare-function flymake-start "flymake" (&optional deferred force))

(defvar-local flymake-mode nil)
(defvar flymake-no-changes-timeout)
(defvar flymake-start-on-save-buffer)

(defvar romacs-problems-before-check-hook nil
  "Functions run before invoking this buffer's checkers.")

(defvar-local flymake-timer nil
  "Timer for starting syntax check.")

(defvar-local flymake-check-start-time nil
  "Time at which syntax check was started.")

(defun flymake--log-1 (level sublog msg &rest args)
  "Write MSG and ARGS to SUBLOG at LEVEL for `flymake-log'."
  (let (;; never popup the log buffer
        (warning-minimum-level :emergency)
        (warning-type-format
         (format " [%s %s]"
                 (or sublog 'flymake)
                 ;; Handle file names with "%" correctly.  (Bug#51549)
                 (replace-regexp-in-string "%" "%%"
                                           (buffer-name (current-buffer))))))
    (display-warning (list 'flymake sublog)
                     (apply #'format-message msg args)
                     (if (numberp level)
                         (or (nth level
                                  '(:emergency :error :warning :debug :debug) )
                             :error)
                       level)
                     "*Flymake log*")))

(defvar flymake-diagnostic-functions nil
  "Special hook of checkers for this buffer.
Each function receives REPORT-FN and must accept additional keyword
arguments.  Check the whole buffer.  No change arguments are supplied.
Return promptly, starting asynchronous work if necessary.  Cancel old
work when asked again.  A checker can call REPORT-FN more than once,
until replaced or removed.

Call (funcall REPORT-FN DIAGNOSTICS &rest OPTIONS) with a list made
using `flymake-make-diagnostic'.  The first report replaces the previous
run's findings, even when the list is empty.  Later reports add to it.

With :region (BEG . END), replace only the local marks intersecting
that region.  Use an empty region to accumulate, or the whole buffer
to replace all local findings, even when the buffer is empty.
With :force t, accept a previous run's reply while the same checker
remains active.  Other keywords are ignored.

A checker that signals an error or calls REPORT-FN with :panic instead
of a list is disabled.  Give a reason with :explanation.  To retry,
toggle `flymake-mode' or call `flymake-start' with a prefix argument.
Only trusted buffers or checkers marked `flymake-always-safe' may run.")

(put 'flymake-diagnostic-functions 'safe-local-variable #'null)

(cl-defstruct romacs-problems--checker
  "One continuous registration.  TOKEN changes with each new run.
A disabled checker keeps its findings and has no token."
  token reported disabled)

(defun romacs-problems--runs ()
  "The checker table owned by this buffer, if any."
  (when-let* ((store (romacs-problems--own)))
    (romacs-problems--store-runs store)))

(defun romacs-problems--checkers (predicate label)
  "List checkers satisfying PREDICATE, showing them if LABEL is supplied."
  (let ((runs (romacs-problems--runs))
        names)
    (unless romacs-problems--store (user-error "Flymake is not initialized"))
    (when runs
      (maphash (lambda (name checker)
                 (when (funcall predicate checker) (push name names)))
               runs))
    (when label
      (message "%s backends: %s" label (mapconcat (lambda (s) (format "%s" s)) names ", ")))
    names))

(defun romacs-problems-running ()
  "Return the checkers running in this buffer."
  (interactive)
  (romacs-problems--checkers #'romacs-problems--checker-token
                             (and (called-interactively-p 'interactive) "Running")))

(defun romacs-problems-disabled ()
  "Return the disabled checkers in this buffer."
  (interactive)
  (romacs-problems--checkers #'romacs-problems--checker-disabled
                             (and (called-interactively-p 'interactive) "Disabled")))

(defun romacs-problems-reporting ()
  "Return the checkers that have replied in this buffer."
  (interactive)
  (romacs-problems--checkers #'romacs-problems--checker-reported
                             (and (called-interactively-p 'interactive) "Reporting")))

(defun romacs-problems--disable (backend checker reason)
  "Stop CHECKER, the registration of BACKEND, because of REASON."
  (setf (romacs-problems--checker-token checker) nil
        (romacs-problems--checker-disabled checker) (or reason t)
        (romacs-problems--checker-reported checker) t)
  (flymake--log-1 :warning 'flymake "Disabling backend %s because %S" backend reason))

(defun romacs-problems--keep (region reported)
  "What to keep after a report for REGION, given whether it REPORTED before."
  (cond ((null region) reported)
        ((and (= (car region) (cdr region)) (> (buffer-size) 0)) t)
        (t (lambda (problem mark)
             (or (not (eq (romacs-problem-locus problem) (current-buffer)))
                 (and mark (overlay-buffer mark)
                      (or (<= (overlay-end mark) (car region))
                          (>= (overlay-start mark) (cdr region)))))))))

(defun romacs-problems--current-p (backend checker token)
  "Whether CHECKER still owns BACKEND's run TOKEN."
  (and token flymake-mode
       (eq token (romacs-problems--checker-token checker))
       (when-let* ((runs (romacs-problems--runs)))
         (eq checker (gethash backend runs)))))

(defun romacs-problems--late (backend)
  "Identify the checker whose reply can no longer be accepted."
  (flymake--log-1 :debug 'flymake "Ignoring late reply from %s" backend))

(defun romacs-problems--report (backend checker token problems region)
  "Publish PROBLEMS from CHECKER for REGION while BACKEND still owns TOKEN."
  (cl-flet ((current-p () (romacs-problems--current-p backend checker token))
            (accept ()
              ;; Another reply can arrive while we find a file's buffer.
              (prog1 (romacs-problems--keep region (romacs-problems--checker-reported checker))
                (setf (romacs-problems--checker-reported checker) t))))
    (if (not (romacs-problems-report backend problems #'current-p #'accept))
        (romacs-problems--late backend)
      (when flymake-check-start-time
        (flymake--log-1 :debug 'flymake "backend %s reported %d diagnostics in %.2f second(s)"
                        backend (length problems) (- (float-time) flymake-check-start-time))))))

(defun romacs-problems-make-report-fn (backend &optional token)
  "Return a callback for BACKEND in this buffer, for its run TOKEN.
A forced reply can override the token only within the same registration."
  (let ((buffer (current-buffer)) (position (point))
        (checker (when-let* ((runs (romacs-problems--runs))) (gethash backend runs))))
    (lambda (action &rest options)
      (if (not (and checker (buffer-live-p buffer)))
          (romacs-problems--late backend)
        (with-current-buffer buffer
          (let ((run (if (plist-get options :force) (romacs-problems--checker-token checker) token)))
            (save-excursion
              (goto-char position)
              (cond ((listp action)
                     (romacs-problems--report backend checker run action (plist-get options :region)))
                    ((not (romacs-problems--current-p backend checker run))
                     (romacs-problems--late backend))
                    ((eq action :panic)
                     (romacs-problems--disable backend checker (plist-get options :explanation))
                     (run-hook-with-args 'romacs-problems-reported-functions nil))
                    (t
                     (romacs-problems--disable backend checker (format "Unknown action %S" action))
                     (error "[Flymake] Expected report, but got unknown key %s" action))))))))))

(defun romacs-problems--invoke (backend checker)
  "Ask BACKEND to report to CHECKER.  Isolate a failing checker."
  (let ((token (romacs-problems--checker-token checker)))
    (flymake--log-1 :debug 'flymake "Running backend %s" backend)
    (condition-case-unless-debug err
        (if (or (trusted-content-p) (function-get backend 'flymake-always-safe))
            (funcall backend (romacs-problems-make-report-fn backend token))
          (message "Disabling %S in %s (untrusted content)" backend (buffer-name))
          (user-error "Disabling %S in %s (untrusted content)" backend (buffer-name)))
      (error
       (when (romacs-problems--current-p backend checker token)
         (romacs-problems--disable backend checker err))))))

(defun romacs-problems--check (force)
  "Start this buffer's checks, retrying disabled ones if FORCE."
  (let* ((store (romacs-problems--here))
         (old (romacs-problems--store-runs store))
         (runs (make-hash-table :test #'eq))
         pending removed)
    ;; Expand inherited hooks exactly as for invocation.  Retire missing
    ;; and superseded tokens before clearing marks or calling any checker.
    (run-hook-wrapped
     'flymake-diagnostic-functions
     (lambda (backend)
       (unless (gethash backend runs)
         (let ((checker (gethash backend old)))
           (when (or (null checker) (and force (romacs-problems--checker-disabled checker)))
             (setq checker (make-romacs-problems--checker)))
           (puthash backend checker runs)
           (unless (romacs-problems--checker-disabled checker)
             (setf (romacs-problems--checker-token checker) (make-symbol "run")
                   (romacs-problems--checker-reported checker) nil)
             (push backend pending))))
       nil))
    (setf (romacs-problems--store-runs store) runs)
    (romacs-problems--await-change)
    (setq flymake-check-start-time (float-time))
    (maphash (lambda (backend _) (unless (gethash backend runs) (push backend removed))) old)
    (when removed
      (run-hook-with-args 'romacs-problems-reported-functions
                          (romacs-problems--forget store removed)))
    (when (and flymake-mode (eq runs (romacs-problems--runs)))
      (romacs-problems-show)
      (run-hooks 'romacs-problems-before-check-hook))
    (dolist (backend (nreverse pending))
      (when (and flymake-mode (eq runs (romacs-problems--runs)))
        (romacs-problems--invoke backend (gethash backend runs))))))

(defun romacs-problems--window ()
  "Return a window displaying this buffer, outside the daemon's initial frame."
  (and (or (not (daemonp)) (not (eq (selected-frame) terminal-frame)))
       (get-buffer-window (current-buffer))))

(defun romacs-problems-start (&optional deferred force)
  "Start a syntax check for the current buffer.
DEFERRED is a list of symbols designating conditions to wait for
before actually starting the check.  If it is nil (the list is
empty), start it immediately, else defer the check to when those
conditions are met.  Currently recognized conditions are
`post-command', for waiting until the current command is over,
`on-display', for waiting until the buffer is actually displayed
in a window.  If DEFERRED is t, wait for all known conditions.

With optional FORCE run even disabled backends.

Interactively, with a prefix arg, FORCE is t."
  (interactive (list nil current-prefix-arg))
  (when (eq deferred t) (setq deferred '(post-command on-display)))
  (let ((buffer (current-buffer)))
    (cl-labels
        ((after-command ()
           (remove-hook 'post-command-hook #'after-command)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (romacs-problems-start (remove 'post-command deferred) force))))
         (on-display ()
           (remove-hook 'window-configuration-change-hook #'on-display t)
           (romacs-problems-start deferred force)))
      (cond ((and this-command (memq 'post-command deferred))
             (add-hook 'post-command-hook #'after-command t))
            ((and (memq 'on-display deferred) (not (romacs-problems--window)))
             (add-hook 'window-configuration-change-hook #'on-display t t))
            (flymake-mode (romacs-problems--check force))))))

(defun romacs-problems--await-change ()
  "Have this buffer's next change ask for a check."
  (add-hook 'after-change-functions 'flymake-after-change-function nil t))

(defun flymake--check-idle (buffer)
  "Check BUFFER, whose editing paused, and wait for its next change."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq flymake-timer nil)
      (when flymake-mode
        (romacs-problems--await-change)
        (when flymake-no-changes-timeout
          (flymake--log-1 :debug 'flymake "starting syntax check after idle for %s seconds" flymake-no-changes-timeout)
          (flymake-start t))))))

(defun flymake-after-change-function (&rest _)
  "Check this buffer once editing pauses for `flymake-no-changes-timeout'.
The first change asks for the check, which covers all that follow until
it starts: the later ones call nothing."
  (when flymake-no-changes-timeout
    (remove-hook 'after-change-functions 'flymake-after-change-function t)
    ;; Another may have cancelled the one it had.
    (unless (memq flymake-timer timer-idle-list)
      (setq flymake-timer (run-with-idle-timer flymake-no-changes-timeout nil
                                               #'flymake--check-idle (current-buffer))))))

(defun flymake-after-save-hook ()
  "Request a check after saving if enabled."
  (when flymake-start-on-save-buffer
    (flymake--log-1 :debug 'flymake "starting syntax check as buffer was saved")
    (flymake-start t)))

(provide 'romacs-problems-check)
;;; romacs-problems-check.el ends here
