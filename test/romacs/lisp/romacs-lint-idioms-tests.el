;;; romacs-lint-idioms-tests.el --- Romacs package guidance -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-lint-snippet)

(defun romacs-lint-idioms-tests--rules (code &optional context)
  "Collect rule names for CODE with optional CONTEXT sources."
  (mapcar (lambda (item) (plist-get item :rule))
          (plist-get (romacs-lint-sources (list (cons nil code)) context) :findings)))

(ert-deftest romacs-lint-idioms-thread-guards ()
  (dolist (code '("(if main-thread (list host port (current-thread)) (cons host port))"
                  "(when (featurep 'threads) (make-thread #'ignore))"
                  "(unless (not main-thread) (thread-join job))"))
    (should-not (romacs-lint-idioms-tests--rules code)))
  (dolist (code '("(when (boundp 'main-thread) (make-thread #'ignore))"
                  "(defun pkg-dispatch (main-thread) (when main-thread (make-thread #'ignore)))"
                  "(let ((main-thread t)) (when main-thread (make-thread #'ignore)))"
                  "(unless (featurep 'threads) (make-thread #'ignore))"
                  "(if main-thread (current-thread) (current-thread))"
                  "(when main-thread (misspelled-worker))"))
    (should (romacs-lint-idioms-tests--rules code))))

(ert-deftest romacs-lint-idioms-term ()
  (should (member "retired-term" (romacs-lint-idioms-tests--rules "(require 'term)")))
  (dolist (code '("(require 'term nil t)" "(require 'term/xterm)"
                  "(when (featurep 'term) (require 'term))"
                  "'(require 'term)" "(require 'term \"vendor-term\")"))
    (should-not (member "retired-term" (romacs-lint-idioms-tests--rules code))))
  (should-not (member "retired-term"
                      (romacs-lint-idioms-tests--rules
                       "(require 'term)" '(("vendor.el" . "(provide 'term)"))))))

(ert-deftest romacs-lint-idioms-json ()
  (dolist (pair '(("json-insert" . "(with-temp-buffer (insert (json-serialize obj :null-object nil)))")
                  ("json-parse-buffer" . "(json-parse-string
                     (with-temp-buffer (insert-file-contents file) (buffer-string))
                     :object-type 'alist)")))
    (let ((rule (car pair)) (code (cdr pair)))
      (should (member rule (romacs-lint-idioms-tests--rules code)))
      (should (member rule (romacs-lint-idioms-tests--rules (concat "(ignore-errors " code ")"))))
      (should-not (member rule (romacs-lint-idioms-tests--rules
                                (concat "(defmacro ignore-errors (&rest body) nil) (ignore-errors " code ")"))))
      (should-not (member rule (romacs-lint-idioms-tests--rules (concat "'" code))))
      (should (string-match-p
               (regexp-quote rule)
               (caddar (romacs-lint-modules-source-findings (list (cons 1 (read code)))))))))
  (dolist (code '("(with-temp-buffer (set-buffer-multibyte nil) (insert (json-serialize obj)))"
                  "(with-temp-buffer (insert (decode-coding-string (json-serialize x) 'utf-8)))"
                  "(with-temp-buffer (json-insert x))"
                  "(defun json-serialize (x) x) (with-temp-buffer (insert (json-serialize x)))"
                  "(json-parse-string (with-temp-buffer (insert-file-contents f)
                     (delete-char 1) (buffer-string)))"))
    (let ((rules (romacs-lint-idioms-tests--rules code)))
      (should-not (member "json-insert" rules))
      (should-not (member "json-parse-buffer" rules)))))

(provide 'romacs-lint-idioms-tests)
;;; romacs-lint-idioms-tests.el ends here
