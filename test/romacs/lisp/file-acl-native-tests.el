;;; file-acl-native-tests.el --- Darwin extended ACLs  -*- lexical-binding: t -*-

;;; Commentary:
;; `file-acl', `set-file-acl' and `copy-file' on Darwin's extended ACLs,
;; as GNU answers them there.  Every ACL is set on a fresh temporary file,
;; and is an allow entry, so it never stops the directory's removal.

;;; Code:

(require 'ert)

(defmacro file-acl-native-tests--in-directory (dir &rest body)
  "Run BODY with DIR bound to a fresh directory, removed afterwards."
  (declare (indent 1) (debug t))
  `(let ((,dir (make-temp-file "acl" t)))
     (unwind-protect (progn ,@body)
       (delete-directory ,dir t))))

(defun file-acl-native-tests--file (dir name &optional entry)
  "A new file NAME in DIR, with `chmod +a' ENTRY when given."
  (let ((file (expand-file-name name dir)))
    (write-region "x" nil file nil 'silent)
    (when entry
      (should (eql 0 (call-process "/bin/chmod" nil nil nil "+a" entry file))))
    file))

(defun file-acl-native-tests--no-entries (file)
  "Whether FILE has no extended ACL entry: no ACL, or an empty one."
  (member (file-acl file) '(nil "!#acl 1\n")))

(ert-deftest file-acl-native-darwin-reads-sets-and-copies ()
  "An extended ACL reads as text, sets from it and survives `copy-file'."
  (skip-unless (eq system-type 'darwin))
  (file-acl-native-tests--in-directory dir
    (let* ((source (file-acl-native-tests--file dir "source" "everyone allow read"))
           (plain (file-acl-native-tests--file dir "plain"))
           (acl (file-acl source)))
      (should (stringp acl))
      (should (string-prefix-p "!#acl 1\n" acl))
      (should (string-search "allow:read" acl))
      (should-not (file-acl plain))
      (should-not (file-acl (expand-file-name "missing" dir)))
      (let ((target (file-acl-native-tests--file dir "target")))
        (should (eq t (set-file-acl target acl)))
        (should (equal (file-acl target) acl)))
      (should-not (set-file-acl plain "not an acl"))
      (should-not (file-acl plain))
      (let ((kept (expand-file-name "kept" dir))
            (dropped (expand-file-name "dropped" dir)))
        (copy-file source kept nil nil nil t)
        (should (equal (file-acl kept) acl))
        (copy-file source dropped)
        (should-not (file-acl dropped))
        ;; A preserving copy of a file with no ACL removes the target's.
        (copy-file plain kept t nil nil t)
        (should (file-acl-native-tests--no-entries kept))))))

(ert-deftest file-acl-native-linux-keeps-access-acl-text ()
  "A file without an access ACL answers its mode bits, as libacl does."
  (skip-unless (eq system-type 'gnu/linux))
  (file-acl-native-tests--in-directory dir
    (let ((file (file-acl-native-tests--file dir "plain")))
      (set-file-modes file #o640)
      (should (equal (file-acl file) "user::rw-\ngroup::r--\nother::---\n")))))

;;; file-acl-native-tests.el ends here
