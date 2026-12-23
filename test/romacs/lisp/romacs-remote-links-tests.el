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

(defun romacs-remote-links-test--put (operation from to)
  "Have OPERATION put FROM at TO, two of the names of one remote file.
Return its error's message or nil, what `file', `link' and `hard' are
then, and the REPLACE argument of each request."
  (let* ((dir (file-name-as-directory (make-temp-file "romacs-remote-links-" t)))
         (remote (concat "/mock:local:" dir))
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
                      (funcall operation (format "%s%s" remote from) (format "%s%s" remote to) t)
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
                     (add-name-to-file link file ,same "text" "file" nil (nil))
                     (add-name-to-file file link nil "text" "text" nil (nil t))
                     (add-name-to-file file hard nil "text" "file" "text" (nil t))))
      (should (equal (list operation from to (romacs-remote-links-test--put operation from to))
                     (list operation from to result))))))

(ert-deftest romacs-remote-links-test-a-new-name-costs-one-request ()
  "Replacing is allowed and asked for once: nothing is there to compare."
  (dolist (operation '(copy-file rename-file add-name-to-file))
    (should (equal (car (last (romacs-remote-links-test--put operation 'file 'new))) '(nil)))))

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
