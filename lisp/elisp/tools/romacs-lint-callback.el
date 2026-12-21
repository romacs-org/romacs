;;; romacs-lint-callback.el --- Check direct mapping callbacks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Inspect literal callbacks on original calls.  A sequence may be empty,
;; so report the calling convention as advice, without predicting a signal.

;;; Code:
(require 'cl-lib)
(require 'romacs-call)
(declare-function romacs-lint--arglist-arity "romacs-lint" (arglist))

(defun romacs-lint-callback--empty-p (form)
  "Recognize a literal empty sequence FORM."
  (member form '(nil [] "" 'nil '[] '"")))

(defun romacs-lint-callback--width (form)
  "How many arguments would the mapping operation in FORM supply?"
  (let ((tail (cddr form)))
    (pcase (car form)
      ('mapatoms (and (cdr form) (not (cdr tail)) 1))
      ('maphash (and tail (not (cdr tail)) 2))
      ((or 'mapcar 'mapc 'mapcan 'seq-map 'seq-do 'seq-filter 'seq-remove
           'seq-every-p 'seq-some 'seq-count)
       (and tail (not (cdr tail)) (not (romacs-lint-callback--empty-p (car tail))) 1))
      ((or 'mapconcat 'seq-find)
       (and tail (not (cddr tail)) (not (romacs-lint-callback--empty-p (car tail))) 1))
      ((or 'seq-map-indexed 'seq-do-indexed 'seq-reduce)
       (and (= (length tail) (if (eq (car form) 'seq-reduce) 2 1))
            (not (romacs-lint-callback--empty-p (car tail))) 2))
      ((or 'cl-mapcar 'cl-mapc 'cl-mapcan 'cl-maplist 'cl-mapl 'cl-mapcon
           'cl-some 'cl-every 'cl-notany 'cl-notevery 'seq-mapn)
       (and tail (not (cl-some #'romacs-lint-callback--empty-p tail)) (length tail))))))

(defun romacs-lint-callback-arglist (args)
  "Return the arity of plain positional ARGS, or nil for other signatures."
  (when (and (proper-list-p args) (cl-every #'symbolp args)
             (not (cl-intersection args '(&key &allow-other-keys &aux &body))))
    (romacs-lint--arglist-arity args)))

(defun romacs-lint-callback--signature (callback own)
  "Resolve literal CALLBACK to (NAME . ARITY), preferring definitions in OWN."
  (pcase callback
    (`(,(or 'quote 'function) ,(and name (pred symbolp)))
     (when-let* ((arity (or (gethash name own) (romacs-call-arity name)))
                 ((consp arity))
                 ((not (eq (cdr arity) 'unevalled))))
       (cons name arity)))
    ((or `(lambda ,args . ,body)
         `(,(or 'quote 'function) (lambda ,args . ,body)))
     (when-let* (((proper-list-p body)) (arity (romacs-lint-callback-arglist args)))
       (cons 'lambda arity)))))

(defun romacs-lint-callback-check (form own emit)
  "Report incompatible callback arities in external call FORM via EMIT.
OWN contains source definitions, including replacements for apply-partially."
  (when-let* ((width (romacs-lint-callback--width form)))
    (let ((callback (cadr form)) (fixed 0))
      (while (and (eq (car-safe callback) 'apply-partially)
                  (not (gethash 'apply-partially own))
                  (consp (cdr callback)) (proper-list-p callback))
        (setq fixed (+ fixed (length (cddr callback)))
              callback (cadr callback)))
      (when-let* ((target (romacs-lint-callback--signature callback own))
                  ((not (romacs-call-takes-p (cdr target) (+ fixed width)))))
        (funcall emit "callback-arity" "hint" (car target)
                 (format "`%s' supplies %d argument%s%s. `%s' expects %s%s. Check the callback or adapt it with a lambda."
                         (car form) width (if (= width 1) "" "s")
                         (if (zerop fixed) "" (format " in addition to %d fixed by apply-partially" fixed))
                         (car target) (romacs-call-range (cdr target))
                         (if (or (eq (car target) 'lambda) (gethash (car target) own))
                             "" " in the lint host")))))))

(provide 'romacs-lint-callback)
;;; romacs-lint-callback.el ends here
