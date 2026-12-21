;;; romacs-lint-package.el --- Review package sources in batch -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Run romacs-lint-package-batch on related local files together.
;; This entry point reads source as data and summarizes unchecked calls.

;;; Code:
(require 'cl-lib)
(require 'romacs-lint-snippet)
(require 'romacs-syntax)

(defun romacs-lint-package--source (file)
  "Read local FILE as a (PATH . CODE) pair for `romacs-lint-sources'."
  (let* ((file-name-handler-alist nil)
         (coding-system-for-read 'utf-8)
         (path (expand-file-name file)))
    (unless (file-regular-p path) (user-error "Expected a regular file"))
    (cons path (romacs-lint--file-text path))))

(defun romacs-lint-package--diagnostic (item)
  "Format ITEM with its first location and any further occurrences."
  (let ((lines (plist-get item :lines))
        (name (plist-get item :symbol))
        (message (plist-get item :message)))
    (format "%s:%d: %s [%s] %s%s%s\n"
            (plist-get item :file) (plist-get item :line)
            (plist-get item :level) (plist-get item :rule)
            (if (or (equal (plist-get item :rule) "read")
                    (string-prefix-p (format "`%s'" name) message))
                "" (concat name ": "))
            message
            (if lines (concat " (also " (mapconcat #'number-to-string (substring lines 1) ", ") ")")
              ""))))

(defun romacs-lint-package--report (findings count reads)
  "Print FINDINGS for COUNT files with READS input failures and return status."
  (let ((opaque 0) (undefined 0) (errors 0) (advice 0))
    (cl-loop for item across findings
             for rule = (plist-get item :rule)
             for hits = (max 1 (length (plist-get item :lines)))
             do (cond
                 ((equal rule "unexpanded") (cl-incf opaque hits))
                 ((and (equal rule "undefined")
                       (not (romacs-lint-snippet--guidance (intern-soft (plist-get item :symbol)))))
                  (cl-incf undefined hits))
                 (t
                  (princ (romacs-lint-package--diagnostic item))
                  (cond ((equal rule "read") (cl-incf reads))
                        ((equal (plist-get item :level) "error") (cl-incf errors))
                        (t (cl-incf advice))))))
    (princ (format "romacs-lint-package: files %d, read errors %d, other errors %d, suggestions %d\n"
                   count reads errors advice))
    (princ (format "Summarized: unexpanded macro uses %d, undefined references without guidance %d\n"
                   opaque undefined))
    (cond ((> reads 0) 2) ((> errors 0) 1) (t 0))))

(defun romacs-lint-package--review (files)
  "Review FILES together, reporting unreadable inputs alongside findings."
  (let (sources (reads 0))
    (dolist (file files)
      (condition-case err
          (push (romacs-lint-package--source file) sources)
        (error
         (cl-incf reads)
         (princ (format "%s:1: error [read] %s\n" file (error-message-string err))))))
    (condition-case err
        (romacs-lint-package--report
         (plist-get (romacs-lint-sources (nreverse sources)) :findings)
         (length files) reads)
      (user-error
       (princ (format "romacs-lint-package: cannot analyze %s: %s\n"
                      (string-join files ", ") (error-message-string err)))
       2))))

(defun romacs-lint-package-batch ()
  "Review remaining command-line files as Lisp data, then exit.
Exit 0 for advice alone, 1 for call errors and 2 for incomplete input."
  (let ((files command-line-args-left))
    (setq command-line-args-left nil)
    (kill-emacs
     (if files
         (romacs-lint-package--review files)
       (princ "Usage: romacs-vm-gui -Q --batch -l romacs-lint-package -f romacs-lint-package-batch FILE ...\n")
       2))))

(provide 'romacs-lint-package)
;;; romacs-lint-package.el ends here
