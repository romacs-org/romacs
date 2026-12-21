;;; romacs-agent-providers-tests.el --- Provider probe lifetime -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-agent-providers)

(defun romacs-agent-providers-tests--probe (input &optional action)
  "Run a local echo probe with INPUT, then apply ACTION if given."
  (let* ((romacs-agent--driver-table (make-hash-table))
         (romacs-agent--models-probes (make-hash-table :test #'equal))
         (instance '(:name "echo" :harness echo :program "cat"))
         (probe (list :argv '("cat") :input input :read (lambda (_) '(:models nil))))
         (root (make-temp-file "romacs-probe-" t))
         (process-environment (cons (concat "XDG_STATE_HOME=" root) process-environment))
         (timer-list nil)
         (answers nil)
         (process nil))
    (puthash 'echo (list 'echo :config-variable "ECHO_HOME" :models-probe (lambda (_) probe))
             romacs-agent--driver-table)
    (unwind-protect
        (progn
          (setq process (romacs-agent--probe-models instance (lambda (answer) (push answer answers))))
          (should (processp process))
          (let ((timeout (seq-find (lambda (timer) (memq process (timer--args timer))) timer-list)))
            (when (stringp input) (should timeout))
            (pcase action
              ((pred functionp) (funcall action process))
              ('timeout (apply (timer--function timeout) (timer--args timeout))))
            (with-timeout (5 (ert-fail "Probe did not complete"))
              (while (null answers) (accept-process-output nil 0.05)))
            (should-not (process-live-p process))
            (should (numberp (gethash "echo" romacs-agent--models-probes)))
            (should-not (seq-some (lambda (timer) (memq process (timer--args timer))) timer-list))
            (when timeout (apply (timer--function timeout) (timer--args timeout)))
            (should (= 1 (length answers)))
            (car answers)))
      (when (process-live-p process) (delete-process process))
      (delete-directory root t))))

(ert-deftest romacs-agent-providers-probe-answer ()
  (should (equal '(:models nil) (romacs-agent-providers-tests--probe "{}\n{}\n"))))

(ert-deftest romacs-agent-providers-probe-delete ()
  (should (equal '(:error "ended unanswered") (romacs-agent-providers-tests--probe "" #'delete-process))))

(ert-deftest romacs-agent-providers-probe-timeout ()
  (should (equal '(:error "no answer") (romacs-agent-providers-tests--probe "" 'timeout))))

(ert-deftest romacs-agent-providers-probe-send-error ()
  (should (stringp (plist-get (romacs-agent-providers-tests--probe 42) :error))))

(ert-deftest romacs-agent-providers-probe-pipe-error ()
  (let ((romacs-agent--driver-table (make-hash-table)) stderr)
    (puthash 'echo '(echo :config-variable "ECHO_HOME") romacs-agent--driver-table)
    (cl-letf (((symbol-function 'make-pipe-process)
               (lambda (&rest args)
                 (setq stderr (plist-get args :buffer))
                 (error "Probe pipe failed"))))
      (should (equal (should-error
                      (romacs-agent--probe-process '(:harness echo) '(:argv ("cat")) nil))
                     '(error "Probe pipe failed"))))
    (should (bufferp stderr))
    (should-not (buffer-live-p stderr))))

(defun romacs-agent-providers-tests--redirect (detach)
  "Redirect a running probe's stderr to a draft, or nowhere if DETACH."
  (with-temp-buffer
    (insert "unsaved draft")
    (let ((draft (current-buffer)) (spawn (symbol-function 'make-process))
          pipe stderr answer)
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args)
                   (setq pipe (plist-get args :stderr)
                         stderr (process-buffer pipe))
                   (apply spawn args))))
        (setq answer
              (romacs-agent-providers-tests--probe
               "" (lambda (process)
                    (with-current-buffer stderr (insert "probe diagnostic\n"))
                    (set-process-buffer pipe (unless detach draft))
                    (delete-process process)))))
      (should (buffer-live-p draft))
      (should (equal "unsaved draft" (with-current-buffer draft (buffer-string))))
      (should-not (buffer-live-p stderr))
      (should-not (process-live-p pipe))
      (should (equal answer '(:error "ended unanswered: probe diagnostic"))))))

(ert-deftest romacs-agent-providers-probe-redirected-stderr ()
  (romacs-agent-providers-tests--redirect nil))

(ert-deftest romacs-agent-providers-probe-detached-stderr ()
  (romacs-agent-providers-tests--redirect t))

(ert-deftest romacs-agent-providers-probe-spawn-error ()
  (let ((romacs-agent--driver-table (make-hash-table))
        (romacs-agent--models-probes (make-hash-table :test #'equal))
        (instance '(:name "echo" :harness echo :program "cat")))
    (puthash 'echo (list 'echo :config-variable "ECHO_HOME"
                         :models-probe (lambda (_) '(:argv ("cat") :input "")))
             romacs-agent--driver-table)
    (dolist (action '(attached detached killed))
      (with-temp-buffer
        (insert "unsaved draft")
        (let ((draft (current-buffer)) pipe stderr answers)
          (remhash "echo" romacs-agent--models-probes)
          (cl-letf (((symbol-function 'make-process)
                     (lambda (&rest args)
                       (setq pipe (plist-get args :stderr)
                             stderr (process-buffer pipe))
                       (pcase action
                         ('detached (set-process-buffer pipe nil))
                         ('killed (kill-buffer stderr)))
                       (error "Probe spawn failed"))))
            (should-not (romacs-agent--probe-models instance (lambda (answer) (push answer answers)))))
          (should (buffer-live-p draft))
          (should (equal "unsaved draft" (with-current-buffer draft (buffer-string))))
          (should (equal answers '((:error "Probe spawn failed"))))
          (should (numberp (gethash "echo" romacs-agent--models-probes)))
          (should-not (process-live-p pipe))
          (should-not (buffer-live-p stderr)))))))

(provide 'romacs-agent-providers-tests)
;;; romacs-agent-providers-tests.el ends here
