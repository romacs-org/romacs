;;; romacs-remote-links-tests.el --- Remote files put onto their other names -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-remote)

(defun romacs-remote-links-test--text (file)
  "What the local FILE holds, the target of a link, or nil."
  (or (file-symlink-p file)
      (and (file-exists-p file)
           (with-temp-buffer (insert-file-contents file) (buffer-string)))))

(defun romacs-remote-links-test--put (operation from to &optional from-host to-host)
  "Have OPERATION put FROM at TO, two of the names of one remote file.
FROM-HOST and TO-HOST are how each names the host, `/mock:local:' by default.
Return its error's message or nil, what `file', `link' and `hard' are
then, and the REPLACE argument of each request."
  (let* ((dir (file-name-as-directory (make-temp-file "romacs-remote-links-" t)))
         (from-name (format "%s%s%s" (or from-host "/mock:local:") dir from))
         (to-name (format "%s%s%s" (or to-host "/mock:local:") dir to))
         (primitive (pcase operation
                      ('copy-file 'romacs--remote-copy)
                      ('rename-file 'romacs--remote-rename)
                      ('add-name-to-file 'romacs--remote-hard-link)))
         (request (symbol-function primitive))
         sent)
    (unwind-protect
        (progn
          (write-region "text" nil (concat dir "file") nil 'silent)
          (make-symbolic-link "file" (concat dir "link"))
          (when (memq 'hard (list from to))
            (add-name-to-file (concat dir "file") (concat dir "hard")))
          (cl-letf (((symbol-function primitive)
                     (lambda (from to replace &rest rest)
                       (push replace sent)
                       (apply request from to replace rest))))
            (cons (condition-case err
                      (funcall operation from-name to-name t)
                    (file-error (cadr err)))
                  (append (mapcar (lambda (name) (romacs-remote-links-test--text (concat dir name)))
                                  '("file" "link" "hard"))
                          (list (nreverse sent))))))
      (delete-directory dir t))))

(ert-deftest romacs-remote-links-test-a-file-put-onto-itself-keeps-its-text ()
  "What would lose the text is refused here, with no request to replace.
An older agent would do it.  Anything else ends as it does in GNU."
  (let ((same "Input and output files are the same"))
    (pcase-dolist (`(,operation ,from ,to . ,result)
                   `((copy-file file file ,same "text" "file" nil (nil))
                     (copy-file link file ,same "text" "file" nil (nil))
                     (copy-file file link ,same "text" "file" nil (nil))
                     (copy-file file hard ,same "text" "file" "text" (nil))
                     (rename-file link file ,same "text" "file" nil (nil))
                     (rename-file file file nil "text" "file" nil (nil t))
                     (rename-file file link nil nil "text" nil (nil t))
                     (rename-file file hard nil "text" "file" "text" (nil t))
                     (add-name-to-file file file ,same "text" "file" nil (nil))
                     (add-name-to-file hard hard ,same "text" "file" "text" (nil))
                     (add-name-to-file link link ,same "text" "file" nil (nil))
                     (add-name-to-file link file ,same "text" "file" nil (nil))
                     (add-name-to-file file link nil "text" "text" nil (nil t))
                     (add-name-to-file file hard nil "text" "file" "text" (nil t))))
      (should (equal (list operation from to (romacs-remote-links-test--put operation from to))
                     (list operation from to result))))))

(ert-deftest romacs-remote-links-test-a-host-named-without-its-method ()
  "The text is kept where only one of the names is that of a remote file to Lisp.
The client reads both, and they name one host."
  (let ((long "/ssh:hop|mock:local:") (short "/hop|mock:local:"))
    (should-not (file-remote-p (concat short "/")))
    (dolist (operation '(copy-file rename-file add-name-to-file))
      (pcase-dolist (`(,from-host ,to-host) `((,long ,short) (,short ,long)))
        (should (equal (list operation from-host
                             (romacs-remote-links-test--put operation 'link 'file from-host to-host))
                       (list operation from-host
                             '("Input and output files are the same" "text" "file" nil (nil)))))))))

(ert-deftest romacs-remote-links-test-a-new-name-costs-one-request ()
  "Replacing is allowed and asked for once: nothing is there to compare."
  (dolist (operation '(copy-file rename-file add-name-to-file))
    (should (equal (car (last (romacs-remote-links-test--put operation 'file 'new))) '(nil)))))

(ert-deftest romacs-remote-links-test-an-integer-asks-before-replacing ()
  "A command passes an integer: the old file goes only when the user says so."
  (dolist (operation '(add-name-to-file make-symbolic-link))
    (dolist (answer '(nil t))
      (let* ((dir (file-name-as-directory (make-temp-file "romacs-remote-links-" t)))
             (remote (concat "/mock:local:" dir))
             (from (if (eq operation 'make-symbolic-link) "new" (concat remote "new")))
             (asked 0))
        (unwind-protect
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) (cl-incf asked) answer)))
              (dolist (name '("new" "old")) (write-region name nil (concat dir name) nil 'silent))
              (funcall operation from (concat remote "other") 1)
              (should (equal (list operation asked) (list operation 0)))
              (if answer
                  (funcall operation from (concat remote "old") 1)
                (should-error (funcall operation from (concat remote "old") 1) :type 'file-already-exists))
              (should (equal (list operation asked) (list operation 1)))
              (should (equal (romacs-remote-links-test--text (concat dir "old")) (if answer "new" "old"))))
          (delete-directory dir t))))))

(ert-deftest romacs-remote-links-test-file-equal-p-follows-links ()
  "A link is the same file as what it leads to, and not as another."
  (let* ((dir (file-name-as-directory (make-temp-file "romacs-remote-links-" t)))
         (remote (concat "/mock:local:" dir)))
    (unwind-protect
        (progn
          (dolist (name '("file" "other")) (write-region "" nil (concat dir name) nil 'silent))
          (make-symbolic-link "file" (concat dir "link"))
          (should (file-equal-p (concat remote "link") (concat remote "file")))
          (should-not (file-equal-p (concat remote "link") (concat remote "other"))))
      (delete-directory dir t))))

(provide 'romacs-remote-links-tests)
;;; romacs-remote-links-tests.el ends here
