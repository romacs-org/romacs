;;; romacs-lint-worker.el --- Find traversals worth a worker VM  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Hint at functions that walk an input list and reach no machine state.
;; Trusted files and drafts share the check through `romacs-lint--worker-hint'.

;;; Code:

(require 'cl-lib)
(declare-function romacs-lint--effect "romacs-lint" (function))

(defun romacs-lint--call-index (calls)
  "Index CALLS by caller, keeping the first definition as `assq' would."
  (let ((definitions (make-hash-table :test #'eq)))
    (dolist (entry calls definitions)
      (unless (gethash (car entry) definitions)
        (puthash (car entry) entry definitions)))))

(defun romacs-lint-worker--safe-call-p (fn)
  "Check FN's current primitive before relying on its byte-opt property."
  (if-let* ((effect (romacs-lint--effect fn)))
      (memq effect '(pure mutates-args))
    (let ((definition (symbol-function fn)))
      (and (subrp definition) (equal (symbol-name fn) (subr-name definition))
           (get fn 'pure)))))

(defun romacs-lint--stateless-p (name definitions)
  "Check NAME against DEFINITIONS from `romacs-lint--call-index'.
Visit each reachable name once, checking external calls against
the VM and byte-opt."
  (let ((seen (make-hash-table :test #'eq))
        (pending (list name))
        (ok t))
    (while (and ok pending)
      (let ((fn (pop pending)))
        (unless (gethash fn seen)
          (puthash fn t seen)
          (if-let* ((entry (gethash fn definitions)))
              (dolist (callee (cdr entry)) (push callee pending))
            (setq ok (romacs-lint-worker--safe-call-p fn))))))
    ok))

(defun romacs-lint--input-loop-p (body args)
  "Does BODY advance an argument in ARGS down a list in a direct loop?"
  (cl-some
   (lambda (form)
     (pcase form
       (`(,(or 'let 'let*) ,bindings . ,terms)
        (and (proper-list-p bindings)
             (romacs-lint--input-loop-p
              terms (cl-loop for arg in args
                             unless (or (memq arg bindings) (assq arg bindings)) collect arg))))
       (`(while ,xs . ,terms)
        (and (memq xs args) (proper-list-p terms)
             (cl-loop for term in terms
                      thereis (and (eq (car-safe term) 'setq) (proper-list-p term)
                                   (equal (plist-get (cdr term) xs) `(cdr ,xs))))))))
   (and (proper-list-p body) body)))

(defun romacs-lint--worker-hint (form callees)
  "Suggest a worker experiment for FORM given CALLEES, or return nil."
  (pcase form
    (`(,(or 'defun 'cl-defun) ,name ,args . ,body)
     (and (fboundp 'isolate-spawn) (fboundp 'romacs--subr-effect) (featurep 'byte-opt)
          (proper-list-p args) (romacs-lint--input-loop-p body args)
          (romacs-lint--stateless-p name callees)
          "Worker candidate: measure a large batch inline and with isolate-spawn. \
Pass inputs explicitly and handle results with isolate-on-done (VM2-ISOLATE)."))))

(provide 'romacs-lint-worker)
;;; romacs-lint-worker.el ends here
