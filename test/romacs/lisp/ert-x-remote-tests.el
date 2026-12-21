;;; ert-x-remote-tests.el --- ERT remote fixture loading -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'tramp)
(require 'ert-x)

(ert-deftest ert-x-remote-temporary-directory-uses-native-transport ()
  (if-let* ((override (getenv "REMOTE_TEMPORARY_FILE_DIRECTORY")))
      (should (equal ert-remote-temporary-file-directory override))
    (let ((dir ert-remote-temporary-file-directory))
      (should (equal (file-remote-p dir 'method) "mock"))
      (should (equal (file-local-name dir) temporary-file-directory))
      (let ((file (make-temp-file (expand-file-name "ert-x-" dir))))
        (unwind-protect
            (progn
              (write-region "loopback" nil file nil 'silent)
              (with-temp-buffer
                (insert-file-contents (file-local-name file))
                (should (equal (buffer-string) "loopback"))))
          (delete-file file))))))

;;; ert-x-remote-tests.el ends here
