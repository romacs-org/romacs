;;; epg-wait-tests.el --- What a finished gpg left unread  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'epg)

(defconst epg-wait-tests--gpg "#!/bin/sh
sleep 60 >/dev/null </dev/null &
echo $! >\"$0.child\"
printf 'gpg: first\\n' >&2
printf '[GNUPG:] NODATA 1\\n'
printf 'gpg: last\\n' >&2
printf '[GNUPG:] UNEXPECTED 0\\n'
exit 2
" "A gpg that ends on its last words, the agent it started holding its
standard error open.")

(defun epg-wait-tests--run (program)
  "Run PROGRAM as gpg to its end: its errors, its standard error, and
whether that was still open."
  (let ((context (cl-letf (((symbol-function 'epg-find-configuration)
                            (lambda (&rest _) `((program . ,program)))))
                   (epg-make-context))))
    (unwind-protect
        (progn
          (epg--start context nil)
          (let ((errors (get-buffer-process (epg-context-error-buffer context))))
            (epg-wait-for-completion context)
            (list (epg-context-result-for context 'error)
                  (epg-context-error-output context)
                  (and (process-live-p errors) t))))
      (epg-reset context))))

(ert-deftest epg-wait-reads-what-gpg-wrote-last ()
  "Its last status and errors are read, though its standard error never ends."
  (let* ((program (make-temp-file "epg-wait-" nil nil epg-wait-tests--gpg))
         (child (concat program ".child")))
    (set-file-modes program #o700)
    (unwind-protect
        (dotimes (_ 10)
          (should (equal (epg-wait-tests--run program)
                         '(((no-data . 1) (unexpected . 0)) "gpg: first\ngpg: last\n" t)))
          (signal-process (string-to-number (with-temp-buffer (insert-file-contents child) (buffer-string)))
                          'TERM))
      (delete-file program)
      (ignore-errors (delete-file child)))))

(provide 'epg-wait-tests)
;;; epg-wait-tests.el ends here
