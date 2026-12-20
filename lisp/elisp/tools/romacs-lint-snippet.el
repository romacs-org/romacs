;;; romacs-lint-snippet.el --- Check draft calls against the running machine -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The file linter loads libraries and expands macros.  A draft for
;; romacs_eval must do neither.  Share the reader, lexical walk, arity
;; checks, owner properties and worker heuristic, skipping opaque forms.

;;; Code:
(require 'cl-lib)
(require 'romacs-lint)

(defun romacs-lint-snippet--check-depth (form depth)
  "Reject lists in FORM nested beyond DEPTH."
  (when (consp form)
    (unless (> depth 0) (user-error "Use lists nested at most 48 levels deep"))
    (while (consp form)
      (romacs-lint-snippet--check-depth (car form) (1- depth))
      (setq form (cdr form)))))

(defun romacs-lint-snippet--read (code on-error)
  "Read bounded CODE without shared reader objects or named character callbacks.
Pass ON-ERROR to the shared reader."
  (unless (and (stringp code) (<= (string-bytes code) 4096))
    (user-error "code must be a string of at most 4096 UTF-8 bytes"))
  (when (or (string-match-p "#[0-9]+[=#]" code) (string-search "\\N{" code))
    (user-error "Omit reader labels and named character escapes"))
  (let ((parsed (romacs-lint-modules-read code on-error)))
    (dolist (entry (car parsed)) (romacs-lint-snippet--check-depth (cdr entry) 48))
    parsed))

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
               (local (assq name own)))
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
                  (arity (if local (cdr local) (romacs-lint--arity name)))
                  ((not (romacs-lint--takes-p arity argc))))
        (funcall emit "arity" "error" name
                 (romacs-lint-snippet--arity-message name argc arity local)))
      (unless local
        (when-let* ((text (romacs-lint--obsolete name))) (funcall emit "obsolete" "warning" name text))
        (when-let* ((text (romacs-lint--call-hint name))) (funcall emit "owner-hint" "hint" name text)))))))

(defun romacs-lint-snippet--form (form own emit)
  "Check FORM with local definitions OWN, passing findings to EMIT."
  (let ((events (condition-case nil
                    (romacs-lint-snippet--events form)
                  (wrong-type-argument
                   (funcall emit "malformed" "error" (if (symbolp (car-safe form)) (car-safe form) 'read)
                            "Check binding and assignment syntax. Variable names must be symbols.")
                   nil)))
        (name (and (eq (car-safe form) 'defun) (cadr form)))
        opaque)
    (dolist (event events)
      (pcase (car event)
        ((or 'call 'function) (romacs-lint-snippet--call event own emit))
        ('unexpanded
         (setq opaque t)
         (funcall emit "unexpanded" "hint" (cadr event) "Macro skipped. Check trusted files with tools/romacs-lint."))))
    (when (and name (not opaque))
      (when-let* ((calls (romacs-lint--inner-callees events))
                  ((not (cl-some (lambda (fn) (assq fn own)) calls)))
                  (hint (romacs-lint--worker-hint name (list (cons name calls)))))
        (funcall emit "worker-candidate" "hint" name hint)))))

(defun romacs-lint-code (code)
  "Check direct calls in up to 4096 UTF-8 bytes of Lisp CODE without running it.
Return a plist with :findings (a vector) and :truncated (t or :false).
Line numbers refer to top-level forms.  Check plain defuns together.
Skip macro bodies.  A worker candidate is a heuristic, not a proof."
  (save-match-data
    (pcase-let* ((line 1)
                 (`(,forms . ,problem) (romacs-lint-snippet--read code (lambda (n) (setq line n))))
                 (own (delq nil (mapcar (lambda (entry) (romacs-lint-snippet--definition (cdr entry))) forms)))
                 (items nil))
      (cl-labels ((emit (rule level name message)
                    (when (>= (length items) 24) (throw 'full t))
                    (push (list :rule rule :level level :line line
                                :symbol (seq-take (symbol-name name) 100)
                                :message (seq-take message 420))
                          items)))
        (let ((cut (catch 'full
                     (when problem (emit "read" "error" 'read problem))
                     (dolist (entry forms)
                       (setq line (car entry))
                       (romacs-lint-snippet--form (cdr entry) own #'emit))
                     :false)))
          (list :findings (vconcat (nreverse items)) :truncated cut))))))

(provide 'romacs-lint-snippet)
;;; romacs-lint-snippet.el ends here
