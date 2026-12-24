;;; romacs-lint-guard.el --- Tests this machine has settled -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Code from GNU asks which Emacs runs it: XEmacs, an old version, one
;; without some C function.  The answer never changes here, so the test and
;; the branch it rules out are dead.  A guard of a primitive that only
;; Romacs has is no such test, an installed host may run Lisp newer than
;; itself.

;;; Code:

(defun romacs-lint-guard--primitive-p (name)
  "Is NAME a function of GNU's that this machine implements natively?"
  ;; GNU's docstrings are found by position in etc/DOC.  Romacs keeps those of
  ;; its own primitives as text, and 0 says that neither has one.
  (and (symbolp name) (fboundp name) (subrp (symbol-function name))
       (let ((doc (internal-subr-documentation (symbol-function name))))
         (and (integerp doc) (> doc 0)))))

(defun romacs-lint-guard--version (op number)
  "The settled answer, `true' or `false', to OP of the major version and NUMBER.
Nil while a later version could still change it."
  (pcase op
    ((or '< '=) (and (< number (+ emacs-major-version (if (eq op '<) 1 0))) 'false))
    ('<= (and (< number emacs-major-version) 'false))
    ('>= (and (<= number emacs-major-version) 'true))
    ('> (and (< number emacs-major-version) 'true))))

(defun romacs-lint-guard--answer (form)
  "The settled answer to test FORM, `true' or `false', or nil."
  (pcase form
    (`(featurep (quote ,(or 'xemacs 'sxemacs))) 'false)
    (`(fboundp (quote ,(pred romacs-lint-guard--primitive-p))) 'true)
    (`(,op emacs-major-version ,(and number (pred integerp))) (romacs-lint-guard--version op number))
    (`(,op ,(and number (pred integerp)) emacs-major-version)
     (romacs-lint-guard--version (alist-get op '((< . >) (> . <) (<= . >=) (>= . <=) (= . =))) number))))

(defun romacs-lint-guard-check (form own emit)
  "Report test FORM through EMIT when its answer is settled.
A head that OWN defines asks something else."
  (when-let* ((answer (romacs-lint-guard--answer form))
              ((not (gethash (car form) own))))
    (funcall emit "settled-guard" "hint" (car form)
             (format "`%S' is always %s in Romacs; fix: drop the test and the code it rules out, unless the file must also run on GNU Emacs"
                     form answer))))

(provide 'romacs-lint-guard)
;;; romacs-lint-guard.el ends here
