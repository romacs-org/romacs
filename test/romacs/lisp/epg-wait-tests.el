;;; epg-wait-tests.el --- What a finished gpg left unread  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'epg)

(defconst epg-wait-tests--gpg "#!/bin/sh
if [ -n \"$HELD\" ]; then sleep 60 >/dev/null </dev/null & echo $! >\"$0.child\"; fi
printf 'gpg: first\\n' >&2
printf '[GNUPG:] NODATA 1\\n'
printf 'gpg: last\\n' >&2
printf '[GNUPG:] UNEXPECTED 0\\n'
exit 2
" "A gpg, and with HELD set the agent it started, which holds its
standard error open.")

(defun epg-wait-tests--busy ()
  "A process with output always waiting, its filter slower than the
longest wait for gpg's standard error."
  (make-process :name "busy" :connection-type 'pipe :noquery t :command '("yes")
                :filter (lambda (&rest _)
                          (let ((end (+ (float-time) 0.15))) (while (< (float-time) end))))))

(defun epg-wait-tests--ended (process)
  "Wait until PROCESS has ended, reading none of its output."
  (let ((limit (+ (float-time) 30)))
    (while (not (member (alist-get 'state (process-attributes (process-id process))) '(nil "Z")))
      (when (> (float-time) limit) (ert-fail '(still-running gpg))))))

(defun epg-wait-tests--run (program)
  "Run PROGRAM as gpg, and wait for it beside a busy process once it has
ended: its errors, its standard error, and whether that was still open."
  (let ((context (cl-letf (((symbol-function 'epg-find-configuration)
                            (lambda (&rest _) `((program . ,program)))))
                   (epg-make-context)))
        (status (symbol-function 'process-status))
        (busy (epg-wait-tests--busy)))
    (unwind-protect
        (progn
          (epg--start context nil)
          (let ((gpg (epg-context-process context))
                (errors (get-buffer-process (epg-context-error-buffer context))))
            (epg-wait-tests--ended gpg)
            ;; Known to have ended with nothing read, as a wait leaves it
            ;; that another process's filter outlasted.
            (cl-letf (((symbol-function 'process-status)
                       (lambda (process) (if (eq process gpg) 'exit (funcall status process)))))
              (epg-wait-for-completion context))
            (list (epg-context-result-for context 'error)
                  (epg-context-error-output context)
                  (and (process-live-p errors) t))))
      (delete-process busy)
      (epg-reset context))))

(ert-deftest epg-wait-reads-what-gpg-wrote-last ()
  "Its last status and errors are read, whatever else has output waiting,
to the end of its standard error, or without one."
  (let* ((program (make-temp-file "epg-wait-" nil nil epg-wait-tests--gpg))
         (child (concat program ".child")))
    (set-file-modes program #o700)
    (unwind-protect
        (dolist (held '(nil t))
          (with-environment-variables (("HELD" (and held "1")))
            (should (equal (epg-wait-tests--run program)
                           (list '((no-data . 1) (unexpected . 0)) "gpg: first\ngpg: last\n" held)))))
      (when (file-exists-p child)
        (signal-process (string-to-number (with-temp-buffer (insert-file-contents child) (buffer-string))) 'TERM)
        (delete-file child))
      (delete-file program))))

(provide 'epg-wait-tests)
;;; epg-wait-tests.el ends here
