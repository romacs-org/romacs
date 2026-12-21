;;; romacs-lint-callback.el --- Check direct mapping callbacks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Inspect literal callbacks on original calls.  A sequence may be empty,
;; so report the calling convention as advice, without predicting a signal.

;;; Code:
(require 'cl-lib)
(require 'romacs-call)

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
    (romacs-call-arglist-arity args)))

(defun romacs-lint-callback--signature (callback own live)
  "Resolve literal CALLBACK to (NAME ARITY ORIGIN) using OWN then LIVE."
  (pcase callback
    (`(,(or 'quote 'function) ,(and name (pred symbolp)))
     (let* ((local (gethash name own))
            (image (and live (gethash name live)))
            (arity (or local image (romacs-call-arity name))))
       (when (and (consp arity) (not (eq (cdr arity) 'unevalled)))
         ;; A live function replacing a worker macro also guides the walker in OWN.
         (list name arity (cond ((eq arity image) "in the live image")
                                (local "in source")
                                (t "in the lint host"))))))
    ((or `(lambda ,args . ,body)
         `(,(or 'quote 'function) (lambda ,args . ,body)))
     (when-let* (((proper-list-p body)) (arity (romacs-lint-callback-arglist args)))
       (list 'lambda arity "in source")))))

(defun romacs-lint-callback-check (form own emit &optional live)
  "Report incompatible callback arities in external call FORM via EMIT.
Use source definitions in OWN before LIVE signatures and the lint host."
  (when-let* ((width (romacs-lint-callback--width form)))
    (let ((callback (cadr form)) (fixed 0))
      (while (and (eq (car-safe callback) 'apply-partially)
                  (not (gethash 'apply-partially own))
                  (consp (cdr callback)) (proper-list-p callback))
        (setq fixed (+ fixed (length (cddr callback)))
              callback (cadr callback)))
      (pcase (romacs-lint-callback--signature callback own live)
        (`(,name ,arity ,origin)
         (unless (romacs-call-takes-p arity (+ fixed width))
           (funcall emit "callback-arity" "hint" name
                    (format "`%s' supplies %d argument%s%s. `%s' expects %s %s. Check the callback or adapt it with a lambda."
                            (car form) width (if (= width 1) "" "s")
                            (if (zerop fixed) "" (format " in addition to %d fixed by apply-partially" fixed))
                            name (romacs-call-range arity) origin))))))))

(provide 'romacs-lint-callback)
;;; romacs-lint-callback.el ends here
