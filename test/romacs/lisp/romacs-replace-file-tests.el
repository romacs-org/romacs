;;; romacs-replace-file-tests.el --- A whole file written in one step -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-replace-file)

(defmacro romacs-replace-file-tests--with (&rest body)
  "BODY with `dir', a fresh directory, and `file', a name in it."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "romacs-replace-" t))) (file (expand-file-name "f" dir)))
     (unwind-protect (progn ,@body) (delete-directory dir t))))

(ert-deftest romacs-replace-file-refuses-a-directory ()
  "Renamed to a name that ends in a slash, the temporary would go into it."
  (romacs-replace-file-tests--with
    (make-directory file)
    (should-error (romacs-replace-file (file-name-as-directory file) (lambda () (insert "text"))) :type 'file-error)
    (should (equal (directory-files-recursively dir "" t) (list file)))))

(ert-deftest romacs-replace-file-a-quit-in-its-first-write-leaves-nothing ()
  "Nor is a file already at the temporary's name taken for its own."
  (romacs-replace-file-tests--with
    (let ((write (symbol-function 'write-region)))
      (cl-letf (((symbol-function 'write-region) (lambda (&rest args) (apply write args) (signal 'quit nil))))
        (should (eq 'quit (condition-case nil (romacs-replace-file file #'ignore) (quit 'quit)))))
      (should-not (directory-files dir nil "tmp"))
      (cl-letf (((symbol-function 'random) (lambda (&rest _) 1)))
        (let ((there (format "%s.%d-1.tmp" file (emacs-pid))))
          (funcall write "mine" nil there nil 'silent)
          (should-error (romacs-replace-file file #'ignore) :type 'file-already-exists)
          (should (equal "mine" (with-temp-buffer (insert-file-contents there) (buffer-string)))))))))

(provide 'romacs-replace-file-tests)
;;; romacs-replace-file-tests.el ends here
