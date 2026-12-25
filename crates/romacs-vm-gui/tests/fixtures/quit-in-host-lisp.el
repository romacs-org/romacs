;;; quit-in-host-lisp.el --- A quit in Lisp the session itself runs -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Loaded by quit_in_host_lisp.rs into a windowed session, which QUIT_CASE
;; tells what to do: a function on that hook signals `quit' once, or fails
;; at every call, and the session says in quit-result what it did afterwards.

;;; Code:

(defun quit-test-say (what)
  "Add WHAT to the result, a line of its own."
  (write-region (concat what "\n") nil (expand-file-name "quit-result" (getenv "HOME")) t 'silent))

(defvar quit-test-hook nil "The hook the case quits in.")

(defun quit-test-quit (&rest _)
  "Leave the hook, then signal `quit'.  A session that runs on says so."
  (remove-hook quit-test-hook #'quit-test-quit)
  (quit-test-say "quit")
  (run-with-timer 1 nil (lambda () (quit-test-say "alive") (kill-emacs 0)))
  (signal 'quit nil))

(defun quit-test-in (hook change)
  "Quit in HOOK, which CHANGE makes due."
  (setq quit-test-hook hook)
  (add-hook hook #'quit-test-quit)
  (funcall change))

(defvar quit-test-runs 0 "How often `quit-test-fail' ran.")

(defun quit-test-fail (&rest _)
  "Fail, by an error and a quit in turn, never with the same words."
  (setq quit-test-runs (1+ quit-test-runs))
  (if (= 0 (% quit-test-runs 2)) (signal 'quit nil)
    (error "Failure %d" quit-test-runs)))

(defun quit-test-count ()
  "Say whether `quit-test-fail' was reported, and whether it runs on and on."
  (let ((runs quit-test-runs))
    (quit-test-say
     (with-current-buffer (messages-buffer)
       (format "said %s" (pcase (how-many "Failure\\|Quit during" (point-min) (point-max))
                           (1 "once") (n n)))))
    (run-with-timer 1 nil (lambda ()
                            (quit-test-say (if (< (- quit-test-runs runs) 20) "idle" "again and again"))
                            (kill-emacs 0)))))

(defun quit-test-start ()
  "Run the case QUIT_CASE names."
  (pcase (getenv "QUIT_CASE")
    ("pre-redisplay"
     (quit-test-in 'pre-redisplay-functions (lambda () (force-mode-line-update t))))
    ("window-change"
     (quit-test-in 'window-buffer-change-functions
                   (lambda () (switch-to-buffer (get-buffer-create "quit-other")))))
    ("echo-area"
     (quit-test-in 'romacs-echo-area-functions (lambda () (message "A message"))))
    ("failing"
     (display-buffer (messages-buffer))
     (add-hook 'pre-redisplay-functions #'quit-test-fail)
     (run-with-timer 1 nil #'quit-test-count))
    ("shutdown"
     (setq quit-test-hook 'kill-emacs-hook)
     (add-hook 'kill-emacs-hook (lambda () (quit-test-say "next function")) t)
     (add-hook 'kill-emacs-hook #'quit-test-quit)
     (signal-process (emacs-pid) 'TERM))))

(run-with-timer 1 nil #'quit-test-start)

;;; quit-in-host-lisp.el ends here
