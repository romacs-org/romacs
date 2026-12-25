;;; romacs-lint-guard.el --- Tests this machine has settled -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Code from GNU asks which Emacs runs it: XEmacs, an old version, one
;; without some C function.  The answer never changes here, so the test and
;; the branch it rules out are dead.
;;
;; Every machine has its primitives and the variables Rust holds before it
;; reads any Lisp, so a guard of one is settled in the first file of the
;; bootstrap too.  What Lisp defines comes with a file, and nothing here
;; says when.
;;
;; A primitive only Romacs has may be younger than the host: an installed
;; one runs newer Lisp of its own generation (etc/romacs-runtime-epoch.d).
;; It had the primitive if that was there when the generation began.

;;; Code:
(require 'cl-lib)
(require 'subr-x)

(defconst romacs-lint-guard--generation "etc/romacs-runtime-epoch.d"
  "Where a tree names the generation of hosts that may run it.")

(defun romacs-lint-guard--primitive-p (name)
  "Is NAME a function of GNU's that this machine implements natively?"
  ;; GNU's docstrings are found by position in etc/DOC.  Romacs keeps those of
  ;; its own primitives as text, and 0 says that neither has one.
  (and (symbolp name) (fboundp name) (subrp (symbol-function name))
       (let ((doc (internal-subr-documentation (symbol-function name))))
         (and (integerp doc) (> doc 0)))))

(defun romacs-lint-guard--variable-p (name)
  "Is NAME a variable of GNU's that Rust holds?  None can be made unbound."
  (let ((doc (and (symbolp name) (get name 'variable-documentation))))
    (and (integerp doc) (> doc 0) (romacs--rust-definition name 'defvar))))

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
    (`(fboundp (,(or 'quote 'function) ,(pred romacs-lint-guard--primitive-p))) 'true)
    (`(boundp (quote ,(pred romacs-lint-guard--variable-p))) 'true)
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

;;;; Romacs's own primitives

(defun romacs-lint-guard--git (root &rest arguments)
  "What git prints for ARGUMENTS in the tree at ROOT, or nil when it fails."
  (with-temp-buffer
    (and (eql 0 (ignore-errors (apply #'call-process "git" nil '(t nil) nil "-C" root arguments)))
         (string-trim (buffer-string)))))

(defun romacs-lint-guard-tested (form)
  "The primitive only Romacs has that FORM tests for, or nil."
  (pcase form
    (`(fboundp (,(or 'quote 'function) ,(and name (pred symbolp) (pred identity))))
     (and (fboundp name) (subrp (symbol-function name)) (not (romacs-lint-guard--primitive-p name)) name))))

(defun romacs-lint-guard-lasting (names root)
  "Those of the primitives NAMES every host that may run the tree at ROOT has.
Such a host has what Rust had when its generation's last fragment was
committed.  None when the tree has no history to say so."
  (when-let* ((sites (cl-loop for name in names
                              for site = (romacs--rust-definition (symbol-function name) nil)
                              when site collect (cons name site)))
              (began (romacs-lint-guard--git root "log" "-1" "--format=%H" "--" romacs-lint-guard--generation))
              ((not (string-empty-p began)))
              (registered (apply #'romacs-lint-guard--git root "grep" "-h" "-F"
                                 (append (cl-loop for (_ _ _ text) in sites append (list "-e" text))
                                         (list began "--") (delete-dups (mapcar #'cadr sites))))))
    (cl-loop for (name _ _ text) in sites when (string-search text registered) collect name)))

(provide 'romacs-lint-guard)
;;; romacs-lint-guard.el ends here
