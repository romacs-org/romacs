;;; jsonrpc-shutdown-tests.el --- JSON-RPC process cleanup -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'jsonrpc)

(defun jsonrpc-shutdown-tests--check (output errors)
  "Check cleanup with OUTPUT and ERRORS each live, nil or current."
  (with-temp-buffer
    (let* ((name "jsonrpc-shutdown-test")
           (proc (make-pipe-process :name name :buffer nil :noquery t))
           (conn (make-instance 'jsonrpc-process-connection :name name :process proc))
           (stdout (process-buffer proc))
           (stderr (jsonrpc-stderr-buffer conn)))
      (unwind-protect
          (progn
            (delete-process proc)
            (jsonrpc-shutdown conn)
            (should (buffer-live-p stdout))
            (should (buffer-live-p stderr))
            (let ((caller (current-buffer)))
              (unless (eq output 'live)
                (set-process-buffer proc (and output caller)))
              (unless (eq errors 'live)
                (process-put proc 'jsonrpc-stderr (and errors caller)))
              (jsonrpc-shutdown conn t)
              (should (buffer-live-p caller))
              (should (eq caller (current-buffer))))
            (should (eq (buffer-live-p stdout) (not (eq output 'live))))
            (should (eq (buffer-live-p stderr) (not (eq errors 'live)))))
        (when (process-live-p proc) (delete-process proc))
        (dolist (buffer (list stdout stderr (jsonrpc--events-buffer conn)))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest jsonrpc-shutdown-detached-stdout ()
  (jsonrpc-shutdown-tests--check nil 'live))

(ert-deftest jsonrpc-shutdown-absent-stderr ()
  (jsonrpc-shutdown-tests--check 'live nil))

(ert-deftest jsonrpc-shutdown-caller-is-process-buffer ()
  (jsonrpc-shutdown-tests--check 'current 'live))

(ert-deftest jsonrpc-shutdown-caller-is-stderr-buffer ()
  (jsonrpc-shutdown-tests--check 'live 'current))

(ert-deftest jsonrpc-shutdown-cleans-both-live-streams ()
  (jsonrpc-shutdown-tests--check 'live 'live))

(provide 'jsonrpc-shutdown-tests)
;;; jsonrpc-shutdown-tests.el ends here
