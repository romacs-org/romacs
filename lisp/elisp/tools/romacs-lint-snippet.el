;;; romacs-lint-snippet.el --- Check draft calls against the running machine -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The file linter loads libraries and expands macros.  A draft for
;; romacs_eval must do neither.  Share the reader, lexical walk, arity
;; checks, owner properties and worker heuristic, skipping opaque forms.

;;; Code:
(require 'cl-lib)
(require 'romacs-lint)

(defun romacs-lint-snippet--read (source)
  "Read SOURCE with label definitions and named escapes made invalid.
Let the reader distinguish active syntax from comments and literal text."
  (unless (and (consp source) (or (null (car source)) (stringp (car source)))
               (stringp (cdr source)))
    (user-error "Expected (PATH . CODE) with string CODE and string or nil PATH"))
  (let* ((code (cdr source))
         (case-fold-search nil)
         (safe (if (string-match-p "#[0-9]+=" code)
                   (replace-regexp-in-string "#[0-9]+=" "#<=" code t t)
                 code))
         (safe (if (string-search "\\N{" safe) (string-replace "\\N{" "\\u{" safe) safe))
         (line 1)
         (parsed (romacs-lint-modules-read safe (lambda (n) (setq line n))))
         (problem (cdr parsed)))
    (when (and problem
               (or (and (not (eq safe code))
                        (or (string-search "unsupported # reader syntax" problem)
                            (string-search "invalid Unicode escape" problem)))
                   (string-search "undefined numbered reference" problem)))
      (if (car source)
          (setq problem "Reader labels and named character escapes are unsupported. Analysis stopped here.")
        (user-error "Omit reader labels and named character escapes")))
    (list (car source) line problem (car parsed))))

(defun romacs-lint-snippet--definition (form)
  "Return (NAME . ARITY) for a plain defun FORM."
  (when (eq (car-safe form) 'defun)
    (unless (and (proper-list-p form) (cadr form) (symbolp (cadr form)) (cddr form)
                 (proper-list-p (nth 2 form)) (cl-every #'symbolp (nth 2 form)))
      (user-error "Expected (defun NAME (ARGS...) BODY...)"))
    (cons (cadr form) (romacs-lint--arglist-arity (nth 2 form)))))

(defun romacs-lint-snippet--events (form)
  "Collect the file linter's events for unexpanded FORM."
  (let ((romacs-lint--unexpanded t)
        (special (make-hash-table :test #'eq))
        events)
    (romacs-lint--walk (if (eq (car-safe form) 'defun)
                           (list 'function (cons 'lambda (cddr form)))
                         form)
                       nil nil special (lambda (event) (push event events)))
    (nreverse events)))

(defun romacs-lint-snippet--arity-message (name argc arity local)
  "Explain ARGC against ARITY, showing NAME's loaded parameters unless LOCAL."
  (let* ((definition (unless local (indirect-function name)))
         (args (and (closurep definition) (help-function-arglist definition t)))
         (print-length nil) (print-level nil))
    (format "Got %d arguments, expected %s%s." argc
            (if (equal (car arity) (cdr arity)) (car arity)
              (format "%s to %s" (car arity) (cdr arity)))
            (if (and (consp args) (proper-list-p args) (cl-every #'symbolp args))
                (format " for %S" (cons name args)) ""))))

(defun romacs-lint-snippet--call (event own emit)
  "Check a call EVENT against OWN definitions and the machine via EMIT."
  (pcase-let* ((`(,kind ,name ,argc ,known) event)
               (local (gethash name own)))
    (when (eq kind 'function) (setq known argc argc nil))
    (cond
     ((and (not local) (not (fboundp name)))
      (unless (member (cons 'function name) known)
        (if (and argc (boundp name))
            (funcall emit "variable-as-function" "error" name
                     "Bound as a variable. Read its value without call parentheses.")
          (funcall emit "undefined" "warning" name
                   (or (romacs-lint--call-hint name)
                       "No function here. Check the name or load its defining library.")))))
     (t
      (when-let* ((argc)
                  (arity (or local (romacs-lint--arity name)))
                  ((not (romacs-lint--takes-p arity argc))))
        (funcall emit "arity" "error" name
                 (romacs-lint-snippet--arity-message name argc arity local)))
      (unless local
        (when-let* ((text (romacs-lint--obsolete name))) (funcall emit "obsolete" "warning" name text))
        (when-let* ((text (romacs-lint--call-hint name))) (funcall emit "owner-hint" "hint" name text)))))))

(defun romacs-lint-snippet--form (form own macros emit)
  "Check FORM with local definitions OWN and MACROS, passing findings to EMIT."
  (let ((events (condition-case nil
                    (romacs-lint-snippet--events form)
                  (wrong-type-argument
                   (funcall emit "malformed" "error" (if (symbolp (car-safe form)) (car-safe form) 'read)
                            "Check binding and assignment syntax. Variable names must be symbols.")
                   nil)))
        (name (and (eq (car-safe form) 'defun) (cadr form)))
        opaque)
    (dolist (event events)
      (when (and (eq (car event) 'call) (gethash (cadr event) macros))
        (setq event (list 'unexpanded (cadr event))))
      (pcase (car event)
        ((or 'call 'function) (romacs-lint-snippet--call event own emit))
        ('unexpanded
         (setq opaque t)
         (funcall emit "unexpanded" "hint" (cadr event) "Macro skipped. Check trusted files with tools/romacs-lint."))))
    (when (and name (not opaque))
      (when-let* ((calls (romacs-lint--inner-callees events))
                  ((not (cl-some (lambda (fn) (gethash fn own)) calls)))
                  (hint (romacs-lint--worker-hint name (list (cons name calls)))))
        (funcall emit "worker-candidate" "hint" name hint)))))

(defun romacs-lint-snippet--index (files own macros)
  "Index plain definitions from FILES in OWN and MACROS."
  (dolist (file files)
    (dolist (entry (nth 3 file))
      (let* ((form (cdr entry))
             (definition (romacs-lint-snippet--definition form)))
        (cond
         (definition
          (unless (gethash (car definition) own)
            (puthash (car definition) (cdr definition) own)))
         ((and (memq (car-safe form) '(defmacro cl-defmacro))
               (consp (cdr form)) (cadr form) (symbolp (cadr form)))
          (puthash (cadr form) t macros)))))))

(defun romacs-lint-snippet--hide-arguments (form macros)
  "Leave calls to source MACROS in freshly read FORM without arguments."
  (let ((pending (if (eq (car-safe form) 'defun) (cdddr form) (list form))))
    (while pending
      (let ((node (pop pending)))
        (when (consp node)
          (cond
           ((eq (car node) 'quote))
           ((gethash (car node) macros) (setcdr node nil))
           (t (while (consp node)
                (when (consp (car node)) (push (car node) pending))
                (setq node (cdr node))))))))))

(defun romacs-lint-sources (sources)
  "Check direct calls across SOURCES without evaluating or expanding them.
Each entry is (PATH . CODE), with string CODE and string PATH or nil
for inline code.  Share plain defuns across sources.  Return a plist
with :findings (a vector) and :truncated (:false).  File findings
include :file.  Line numbers refer to top-level forms."
  (unless (proper-list-p sources) (user-error "Expected a list of sources"))
  (save-match-data
    (let ((files (mapcar #'romacs-lint-snippet--read sources))
          (own (make-hash-table :test #'eq))
          (macros (make-hash-table :test #'eq))
          items)
      (romacs-lint-snippet--index files own macros)
      (pcase-dolist (`(,path ,line ,problem ,forms) files)
        (cl-labels ((emit (rule level name message)
                      (push (append (list :rule rule :level level :line line
                                          :symbol (symbol-name name) :message message)
                                    (and path (list :file path)))
                            items)))
          (when problem (emit "read" "error" 'read problem))
          (dolist (entry forms)
            (setq line (car entry))
            (when (> (hash-table-count macros) 0)
              (romacs-lint-snippet--hide-arguments (cdr entry) macros))
            (romacs-lint-snippet--form (cdr entry) own macros #'emit))))
      (list :findings (vconcat (nreverse items)) :truncated :false))))

(defun romacs-lint-code (code)
  "Check direct calls in Lisp CODE without running it.
Return findings as in `romacs-lint-sources'.  Skip macro bodies.
A worker candidate is a heuristic, not a proof."
  (romacs-lint-sources (list (cons nil code))))

(provide 'romacs-lint-snippet)
;;; romacs-lint-snippet.el ends here
