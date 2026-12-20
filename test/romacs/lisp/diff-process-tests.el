;;; diff-process-tests.el --- Asynchronous diff output  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
(require 'diff)
(require 'ert)
(require 'ert-x)

(defun diff-process-tests--run (check)
  "Call CHECK with the diff process and output buffer before any output."
  (ert-with-temp-directory temporary-file-directory :suffix "-diff"
    (with-temp-buffer
      (let ((output (current-buffer))
            (diff-use-labels nil)
            proc)
        (unwind-protect
            (with-temp-buffer
              (insert "caller")
              (cl-letf (((symbol-function 'start-process)
                         (lambda (name buffer _program &rest _args)
                           (setq proc (make-pipe-process
                                       :name name :buffer buffer :noquery t)))))
                (diff-no-select (current-buffer) (current-buffer) nil nil output))
              (should (= 2 (length (directory-files temporary-file-directory
                                                    nil "^buffer-content-"))))
              (funcall check proc output)
              (should (equal (buffer-string) "caller"))
              (should (= (point) (point-max)))
              (should-not (local-variable-p 'whitespace-style)))
          (when proc
            (set-process-sentinel proc #'ignore)
            (delete-process proc)))))))

(ert-deftest diff-process-filter-after-detachment ()
  (diff-process-tests--run
   (lambda (proc output)
     (let ((before (with-current-buffer output (buffer-string))))
       (set-process-buffer proc nil)
       (funcall (process-filter proc) proc "late output")
       (should (equal before (with-current-buffer output (buffer-string))))))))

(ert-deftest diff-process-sentinel-after-detachment ()
  (diff-process-tests--run
   (lambda (proc output)
     (let ((before (with-current-buffer output (buffer-string))))
       (set-process-buffer proc nil)
       (funcall (process-sentinel proc) proc "finished\n")
       (should-not (directory-files temporary-file-directory nil "^buffer-content-"))
       (should (equal before (with-current-buffer output (buffer-string))))))))

(ert-deftest diff-process-live-output-and-cleanup ()
  (diff-process-tests--run
   (lambda (proc output)
     (funcall (process-filter proc) proc "first\n")
     (with-current-buffer output
       (should (= (point) (process-mark proc) (point-max)))
       (goto-char (point-min)))
     (funcall (process-filter proc) proc "second\n")
     (with-current-buffer output
       (should (= (point) (point-min)))
       (should (= (process-mark proc) (point-max))))
     (funcall (process-sentinel proc) proc "finished\n")
     (should-not (directory-files temporary-file-directory nil "^buffer-content-"))
     (with-current-buffer output
       (should (search-forward "first\nsecond\n\nDiff finished" nil t))))))

;;; diff-process-tests.el ends here
