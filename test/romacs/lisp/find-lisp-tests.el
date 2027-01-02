;;; find-lisp-tests.el --- The order find-lisp walks and returns  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
(require 'ert)
(require 'find-lisp)

(defun find-lisp-tests--walk (root)
  "Walk ROOT in name order, accepting everything but \".\" and \"..\".
Return (FILES . CALLS): the result, and each predicate call in order
as (KIND FILE DIRECTORY).  All names are relative to ROOT."
  (let* ((list-directory (symbol-function 'directory-files))
         (relative (lambda (name) (substring name (length root))))
         calls files)
    (cl-letf (((symbol-function 'directory-files)
               (lambda (directory &rest _) (funcall list-directory directory))))
      (setq files (find-lisp-find-files-internal
                   (directory-file-name root)
                   (lambda (file directory)
                     (push (list 'file file (funcall relative directory)) calls)
                     (not (member file '("." ".."))))
                   (lambda (file directory)
                     (push (list 'descend file (funcall relative directory)) calls)
                     (not (member file '("." ".." "skipped")))))))
    (cons (mapcar relative files) (nreverse calls))))

(ert-deftest find-lisp-lists-contents-before-their-directory ()
  "Files and directories come in walk order, and so do the predicate calls."
  (let ((root (file-name-as-directory (make-temp-file "find-lisp-" t))))
    (unwind-protect
        (progn
          (dolist (directory '("b/d" "empty" "skipped"))
            (make-directory (expand-file-name directory root) t))
          (dolist (file '("a" "b/c" "b/d/e" "b/f" "skipped/g" "z"))
            (write-region "" nil (expand-file-name file root) nil 'silent))
          (pcase-let ((`(,files . ,calls) (find-lisp-tests--walk root)))
            (should (equal files '("a" "b/c" "b/d/e" "b/d" "b/f" "b" "empty" "skipped" "z")))
            (should (equal calls
                           '((descend "." "") (file "." "") (descend ".." "") (file ".." "")
                             (file "a" "")
                             (descend "b" "")
                             (descend "." "b/") (file "." "b/") (descend ".." "b/") (file ".." "b/")
                             (file "c" "b/")
                             (descend "d" "b/")
                             (descend "." "b/d/") (file "." "b/d/")
                             (descend ".." "b/d/") (file ".." "b/d/")
                             (file "e" "b/d/")
                             (file "d" "b/")
                             (file "f" "b/")
                             (file "b" "")
                             (descend "empty" "")
                             (descend "." "empty/") (file "." "empty/")
                             (descend ".." "empty/") (file ".." "empty/")
                             (file "empty" "")
                             (descend "skipped" "") (file "skipped" "")
                             (file "z" ""))))))
      (delete-directory root t))))

;;; find-lisp-tests.el ends here
