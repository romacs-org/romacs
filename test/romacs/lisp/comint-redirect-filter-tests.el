;;; comint-redirect-filter-tests.el --- Tests for comint-redirect-filter -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Focused tests for `comint-redirect-filter' covering late output on
;; detached or killed-buffer processes alongside live redirection and echo.

;;; Code:

(require 'ert)
(require 'comint)

(defun comint-redirect-filter-tests--start-child (buffer script)
  "Start a pipe subprocess in BUFFER running shell SCRIPT."
  (let ((proc (make-process :name "comint-redirect-filter-tests"
                            :command (list "sh" "-c" script)
                            :buffer buffer
                            :connection-type 'pipe
                            :sentinel #'ignore
                            :noquery t)))
    (with-current-buffer buffer
      (set-marker (process-mark proc) (point-max)))
    proc))

(defun comint-redirect-filter-tests--drain (proc)
  "Accept output from PROC until it exits and EOF is observed."
  (with-timeout (10 (error "Timed out waiting for test process"))
    (while (or (eq (process-status proc) 'run)
               (accept-process-output proc 0.05))
      (accept-process-output proc 0.05))))

(defun comint-redirect-filter-tests--wait-ready (proc)
  "Wait until PROC prints its readiness marker."
  (let ((seen ""))
    (set-process-filter proc (lambda (_p s) (setq seen (concat seen s))))
    (with-timeout (10 (error "Timed out waiting for test process readiness"))
      (while (not (string-search "READY\n" seen))
        (accept-process-output proc 0.05)))))

(defun comint-redirect-filter-tests--run-late-output (teardown)
  "Reproduce late output after TEARDOWN detaches or kills the comint buffer."
  (let* ((comint-buf (generate-new-buffer " *comint-redirect-comint*"))
         (out-buf (generate-new-buffer " *comint-redirect-out*"))
         (other-buf (generate-new-buffer " *comint-redirect-other*"))
         (other-out (generate-new-buffer " *comint-redirect-other-out*"))
         (orig-calls nil)
         (filter-calls 0)
         (orig-filter (lambda (_p str) (push str orig-calls)))
         (proc (comint-redirect-filter-tests--start-child
                comint-buf
                "trap 'printf \"late-line\\nPROMPT> \"; exit 0' HUP; printf 'READY\\n'; read -r go; printf 'late-line\\nPROMPT> '")))
    (unwind-protect
        (progn
          (comint-redirect-filter-tests--wait-ready proc)
          (with-current-buffer comint-buf
            (comint-redirect-setup out-buf comint-buf "PROMPT> " t))
          (with-current-buffer other-buf
            (insert "keep-me")
            (comint-redirect-setup other-out other-buf "PROMPT> " t))
          (set-process-filter proc orig-filter)
          (add-function :around (process-filter proc) #'comint-redirect-filter)
          (add-function :before (process-filter proc)
                        (lambda (_p _s) (setq filter-calls (1+ filter-calls))))
          (funcall teardown proc comint-buf)
          (with-current-buffer other-buf
            (when (process-live-p proc)
              (ignore-errors (process-send-string proc "go\n")))
            (comint-redirect-filter-tests--drain proc)
            (should (eq (current-buffer) other-buf))
            (should (equal (buffer-string) "keep-me")))
          (should (> filter-calls 0))
          (should (equal (with-current-buffer out-buf (buffer-string)) ""))
          (should (equal (with-current-buffer other-out (buffer-string)) ""))
          (when (buffer-live-p comint-buf)
            (should (equal (with-current-buffer comint-buf (buffer-string)) "")))
          (should (null orig-calls)))
      (when (process-live-p proc) (delete-process proc))
      (dolist (buf (list comint-buf out-buf other-buf other-out))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest comint-redirect-filter-ignores-late-output-after-detach ()
  (comint-redirect-filter-tests--run-late-output
   (lambda (proc _buf)
     (set-process-buffer proc nil))))

(ert-deftest comint-redirect-filter-ignores-late-output-after-buffer-kill ()
  (comint-redirect-filter-tests--run-late-output
   (lambda (_proc buf)
     (let ((kill-buffer-query-functions nil))
       (kill-buffer buf)))))

(ert-deftest comint-redirect-filter-direct-call-detached-and-nil-process ()
  (let* ((comint-buf (generate-new-buffer " *comint-redirect-direct*"))
         (out-buf (generate-new-buffer " *comint-redirect-direct-out*"))
         (other-buf (generate-new-buffer " *comint-redirect-direct-other*"))
         (orig-calls nil)
         (orig-filter (lambda (_p str) (push str orig-calls)))
         (proc (comint-redirect-filter-tests--start-child
                comint-buf "cat >/dev/null")))
    (unwind-protect
        (progn
          (with-current-buffer comint-buf
            (comint-redirect-setup out-buf comint-buf "PROMPT> " t))
          (with-current-buffer other-buf
            (insert "untouched")
            (should-not (comint-redirect-filter orig-filter nil "drop\n"))
            (set-process-buffer proc nil)
            (should-not (comint-redirect-filter orig-filter proc "drop\n"))
            (set-process-buffer proc comint-buf)
            (let ((kill-buffer-query-functions nil))
              (kill-buffer comint-buf))
            (should-not (comint-redirect-filter orig-filter proc "drop\n"))
            (should (eq (current-buffer) other-buf))
            (should (equal (buffer-string) "untouched")))
          (should (equal (with-current-buffer out-buf (buffer-string)) ""))
          (should (null orig-calls)))
      (when (process-live-p proc) (delete-process proc))
      (dolist (buf (list comint-buf out-buf other-buf))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest comint-redirect-filter-preserves-live-redirection-without-echo ()
  (let* ((comint-buf (generate-new-buffer " *comint-redirect-live*"))
         (out-buf (generate-new-buffer " *comint-redirect-live-out*"))
         (hook-count 0)
         (proc (comint-redirect-filter-tests--start-child
                comint-buf
                "read -r cmd; printf 'body-%s\\nPROMPT> ' \"$cmd\"; read -r more; printf 'after\\n'")))
    (unwind-protect
        (progn
          (with-current-buffer comint-buf
            (comint-mode)
            (setq-local comint-prompt-regexp "PROMPT> ")
            (insert "PROMPT> ")
            (set-marker (process-mark proc) (point-max))
            (set-process-filter proc #'comint-output-filter)
            (add-hook 'comint-redirect-hook (lambda () (setq hook-count (1+ hook-count))) nil t)
            (comint-redirect-send-command-to-process "ping" out-buf proc nil t)
            (with-timeout (10 (error "Timed out waiting for redirection"))
              (while (null comint-redirect-completed)
                (accept-process-output proc 0.05)))
            (should (eq (process-filter proc) #'comint-output-filter))
            (should (= hook-count 1))
            (should (equal (buffer-string) "PROMPT> "))
            (process-send-string proc "next\n")
            (comint-redirect-filter-tests--drain proc)
            (should (equal (buffer-string) "PROMPT> after\n")))
          (should (equal (with-current-buffer out-buf (buffer-string)) "body-ping\n")))
      (when (process-live-p proc) (delete-process proc))
      (dolist (buf (list comint-buf out-buf))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest comint-redirect-filter-preserves-live-redirection-with-echo ()
  (let* ((comint-buf (generate-new-buffer " *comint-redirect-echo*"))
         (out-buf (generate-new-buffer " *comint-redirect-echo-out*"))
         (proc (comint-redirect-filter-tests--start-child
                comint-buf
                "read -r cmd; printf 'echoed-%s\\nPROMPT> ' \"$cmd\"")))
    (unwind-protect
        (progn
          (with-current-buffer comint-buf
            (comint-mode)
            (setq-local comint-prompt-regexp "PROMPT> ")
            (insert "PROMPT> ")
            (set-marker (process-mark proc) (point-max))
            (set-process-filter proc #'comint-output-filter)
            (comint-redirect-send-command-to-process "hello" out-buf proc t t)
            (comint-redirect-filter-tests--drain proc)
            (should comint-redirect-completed)
            (should (eq (process-filter proc) #'comint-output-filter))
            (should (equal (buffer-string) "PROMPT> echoed-hello\nPROMPT> ")))
          (should (equal (with-current-buffer out-buf (buffer-string)) "echoed-hello\n")))
      (when (process-live-p proc) (delete-process proc))
      (dolist (buf (list comint-buf out-buf))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest comint-redirect-filter-skips-echo-if-hook-detaches-process ()
  (let* ((comint-buf (generate-new-buffer " *comint-redirect-hook*"))
         (out-buf (generate-new-buffer " *comint-redirect-hook-out*"))
         (other-buf (generate-new-buffer " *comint-redirect-hook-other*"))
         (orig-calls nil)
         (orig-filter (lambda (_p str) (push str orig-calls)))
         (proc (comint-redirect-filter-tests--start-child
                comint-buf "cat >/dev/null")))
    (unwind-protect
        (progn
          (with-current-buffer comint-buf
            (comint-redirect-setup out-buf comint-buf "PROMPT> " t)
            (add-hook 'comint-redirect-hook
                      (lambda () (set-process-buffer proc nil))
                      nil t))
          (set-process-filter proc orig-filter)
          (add-function :around (process-filter proc) #'comint-redirect-filter)
          (with-current-buffer other-buf
            (insert "stay")
            (funcall (process-filter proc) proc "done\nPROMPT> ")
            (should (eq (current-buffer) other-buf))
            (should (equal (buffer-string) "stay")))
          (should (equal (with-current-buffer out-buf (buffer-string)) "done\n"))
          (should (null orig-calls)))
      (when (process-live-p proc) (delete-process proc))
      (dolist (buf (list comint-buf out-buf other-buf))
        (when (buffer-live-p buf) (kill-buffer buf))))))

;;; comint-redirect-filter-tests.el ends here
