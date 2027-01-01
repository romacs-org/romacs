;;; romacs-agent-operations-tests.el --- Operation contracts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'romacs-agent-test-state)
(require 'romacs-agent-tools)
(require 'romacs-lint)

(ert-deftest romacs-agent-operations-restricted-action-cannot-leak-or-run ()
  "Adding an operation after startup updates the tool and both access modes."
  (let ((operations nil) (romacs-mcp-tools nil) (romacs-mcp--catalog-cache nil)
        (romacs-mcp-full-access t))
    (eval '(defun sample-echo (item &optional flags)
             "Echo ITEM."
             (declare (operation sample (item record) (flags strings) :reads t))
             (interactive (list (read-string "Item: ")))
             (list :item item :flags flags :quiet inhibit-interaction)) t)
    (eval '(defun sample-run (program)
             "Run PROGRAM."
             (declare (operation sample (program string) :runs t))
             (error "Reached %s" program)) t)
    (let* ((item (romacs-mcp--object "value" 7 "active" :false "tags" []))
           (args (romacs-mcp--object "action" "echo" "item" item "flags" ["a"]))
           (params (romacs-mcp--object "name" "sample" "arguments" args))
           (full (romacs-mcp-tool-catalog))
           (romacs-mcp-full-access nil)
           (descriptor (romacs-mcp--json-text (romacs-mcp--tool-list))))
      (should-not (equal full (romacs-mcp-tool-catalog)))
      (should (string-search "Echo ITEM" descriptor))
      (should-not (string-match-p "program\\|run" descriptor))
      (let ((reply (json-parse-string (gethash "text" (aref (gethash "content" (romacs-mcp--call params t)) 0)))))
        (should (eq (gethash "quiet" reply) t))
        (should (equal (gethash "flags" reply) ["a"]))
        (should (equal (gethash "tags" (gethash "item" reply)) []))
        (should (eq (gethash "active" (gethash "item" reply)) :false))
        (should (= (gethash "value" (gethash "item" reply)) 7)))
      (puthash "flags" [] args)
      (let ((result (gethash "text" (aref (gethash "content" (romacs-mcp--call params t)) 0))))
        (should (equal (gethash "flags" (json-parse-string result)) [])))
      (puthash "flags" [1] args)
      (should (string-search "echo(item, flags?)" (romacs-mcp--json-text (romacs-mcp--call params t))))
      (puthash "arguments" (romacs-mcp--object "action" "run") params)
      (let ((reply (romacs-mcp--call params t)))
        (should (eq t (gethash "isError" reply)))
        (should-not (string-search "program" (romacs-mcp--json-text reply)))))))

(ert-deftest romacs-agent-operations-invalid-arguments-never-reach-the-body ()
  "A sibling's argument is in the tool schema, but is unknown to this action."
  (let ((operations nil) (romacs-mcp-tools nil))
    (should-error (eval '(defun sample-bad (x) (declare (operation sample (y string))) x) t))
    (eval '(defun sample-write (text) "Write TEXT."
             (declare (operation sample (text string))) (error "Unexpected write")) t)
    (eval '(defun sample-other (path) "Show PATH."
             (declare (operation sample (path string))) path) t)
    (dolist (args (list (romacs-mcp--object "action" "write")
                        (romacs-mcp--object "action" "write" "text" "x" "path" "y")))
      (let ((reply (romacs-mcp--call (romacs-mcp--object "name" "sample" "arguments" args) t)))
        (should (eq (gethash "isError" reply) t))
        (should (string-search "write(text)" (romacs-mcp--json-text reply)))))))

(ert-deftest romacs-agent-operations-redefinition-replaces-help-schema-and-name ()
  "Edits to a live function must not leave the old action behind."
  (let ((operations nil) (romacs-mcp-tools nil))
    (eval '(defun sample-read (value) "Old." (declare (operation sample (value string))) value) t)
    (eval '(defun sample-read (value) "New." (declare (operation sample (value string))) value) t)
    (should (string-search "New." (romacs-mcp--json-text (romacs-mcp--tool-list))))
    (eval '(defun sample-read (value) "New." (declare (operation sample (value integer))) value) t)
    (should (string-search "integer" (romacs-mcp--json-text (romacs-mcp--tool-list))))
    (eval '(defun sample-read (value) "Now." (declare (operation sample (value integer) :name show)) value) t)
    (let ((description (romacs-mcp--json-text (romacs-mcp--tool-list))))
      (should (string-search "show(value)" description))
      (should-not (string-search "read(value)" description)))
    (operation-declare 'sample-read nil)
    (should-not (assoc "sample" (romacs-mcp--available-tools)))))

(ert-deftest romacs-agent-operations-broken-action-leaves-list-help-and-siblings-working ()
  (let ((operations nil) (debug-on-error t))
    (eval '(defun sample-read () "Read." (declare (operation sample)) (list :missing nil :no :false)) t)
    (eval '(defun sample-bad () "Bad." (declare (operation sample)) nil) t)
    (function-put 'sample-bad 'function-documentation '(car 1))
    (eval '(defun sample-stale () (declare (operation sample)) nil) t)
    (function-put 'sample-stale 'operation '(sample "stale" :function sample-stale :args ((123 string))))
    (eval '(defun sample-gone () (declare (operation sample)) nil) t)
    (fmakunbound 'sample-gone)
    (eval '(defun sample-clash () (declare (operation romacs_help)) "Wrong tool") t)
    (let ((descriptor (romacs-mcp--json-text (romacs-mcp--tool-list))))
      (should (string-search "read(): Read." descriptor))
      (should-not (string-search "stale(" descriptor))
      (should-not (string-search "clash()" descriptor))
      (should-not (string-search "gone()" descriptor)))
    (let* ((help (romacs-mcp--call (romacs-mcp--object "name" "romacs_help" "arguments" (romacs-mcp--object)) t))
           (params (romacs-mcp--object "name" "sample" "arguments" (romacs-mcp--object "action" "read")))
           (reply (json-parse-string (gethash "text" (aref (gethash "content" (romacs-mcp--call params t)) 0)))))
      (should (string-search "sample actions:" (romacs-mcp--json-text help)))
      (should (eq (gethash "missing" reply) :null))
      (should (eq (gethash "no" reply) :false)))))

(ert-deftest romacs-agent-operations-loading-library-keeps-users-search-and-sends-no-change ()
  (let* ((operations (copy-sequence operations)) (changes 0)
         (operation-change-hook (cons (lambda () (cl-incf changes)) operation-change-hook)))
    (eval '(defun sample-find () "My search." (declare (operation library :name search)) "Mine") t)
    (load "library-operations" nil t)
    (let* ((params (romacs-mcp--object "name" "library" "arguments" (romacs-mcp--object "action" "search")))
           (reply (romacs-mcp--call params t)))
      (should (equal "Mine" (gethash "text" (aref (gethash "content" reply) 0))))
      (should (= changes 1)))))

(ert-deftest romacs-agent-operations-lint-requires-cookie-on-the-line-above ()
  (let* ((text ";;;###autoload
(defun k-ok () (declare (operation k)) nil)
;;;###autoload

(defun k-late () (declare (operation k)) nil)
(defun k-plain () nil)")
         (hits (romacs-lint--source-findings (car (romacs-lint-read text)) text nil "sample.el" nil)))
    (should (equal (length hits) 1))
    (should (string-search "k-late" (caddar hits)))
    (should (string-search ";;;###autoload" (caddar hits)))))

(provide 'romacs-agent-operations-tests)
;;; romacs-agent-operations-tests.el ends here
