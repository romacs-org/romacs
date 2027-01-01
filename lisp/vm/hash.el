;;; hash.el --- hash tables whose test is a Lisp function  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The Lisp halves of `gethash', `puthash' and `remhash'.  The primitive
;; enters one with its own arguments when it cannot run the functions that
;; `define-hash-table-test' named by itself (hash/user.rs).  The functions are
;; called here as any Lisp is, so they can signal, throw, wait or change the
;; table.  Each `romacs--hash-find', `-store' or `-drop' is one native step
;; (prims/hash_probe.rs).  While its answer has a cdr, the test must say
;; whether KEY is the key in its car.  The next step takes both.

;;; Code:

(defun romacs--hash-get (key table &optional default)
  "Return KEY's value in TABLE, whose test is a Lisp function, or DEFAULT."
  (let* ((functions (romacs--hash-functions table))
         (test (cdr functions))
         (code (funcall (car functions) key))
         (entry (romacs--hash-find table key code nil nil)))
    (while (cdr entry)
      (setq entry (romacs--hash-find table key code entry
                                     (funcall test key (car entry)))))
    (if entry (car entry) default)))

(defun romacs--hash-put (key value table)
  "Store VALUE for KEY in TABLE, whose test is a Lisp function.
Return VALUE."
  (let* ((functions (romacs--hash-functions table))
         (test (cdr functions))
         (code (funcall (car functions) key))
         (entry (romacs--hash-store table key value code nil nil)))
    (while entry
      (setq entry (romacs--hash-store table key value code entry
                                      (funcall test key (car entry)))))
    value))

(defun romacs--hash-remove (key table)
  "Remove KEY from TABLE, whose test is a Lisp function.  Return nil."
  (let* ((functions (romacs--hash-functions table))
         (test (cdr functions))
         (code (funcall (car functions) key))
         (entry (romacs--hash-drop table key code nil nil)))
    (while entry
      (setq entry (romacs--hash-drop table key code entry
                                     (funcall test key (car entry)))))
    nil))

;;; hash.el ends here
