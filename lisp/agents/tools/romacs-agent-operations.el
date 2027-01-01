;;; romacs-agent-operations.el --- One tool per operation subject -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Build one tool per subject from the functions available now.  Listing
;; tools reads autoload documentation without loading the libraries.

;;; Code:

(require 'cl-lib)
(require 'operation)
(require 'romacs-mcp)
(require 'romacs-agent-page)
(require 'subr-x)

(defun romacs-agent-operations--type (type)
  "The MCP schema for TYPE."
  (pcase type
    ('record "object")
    ((or 'strings 'numbers 'records)
     (romacs-mcp--object "type" "array" "items"
                         (romacs-mcp--object "type" (pcase type ('strings "string") ('numbers "number") (_ "object")))))
    ('symbol "string")
    (_ (symbol-name type))))

(defun romacs-agent-operations--properties (ops)
  "Combine OPS' arguments.  Until a type conflict is fixed, check it per action."
  (let ((args (cl-loop for op in ops append (plist-get (cdr op) :args))))
    (cons (cons "action" (romacs-mcp--object "type" "string" "enum" (vconcat (mapcar #'car ops))))
          (cl-loop for (arg . specs) in (seq-group-by #'car args)
                   for types = (delete-dups (mapcar #'cadr specs))
                   collect (cons (symbol-name arg) (if (cdr types) (romacs-mcp--object)
                                                    (romacs-agent-operations--type (car types))))))))

(defun romacs-agent-operations--record (value)
  "Decode VALUE as plists, retaining arrays, null and false inside records."
  (cond ((hash-table-p value)
         (cl-loop for k being the hash-keys of value using (hash-values v)
                  append (list (intern (concat ":" k)) (romacs-agent-operations--record v))))
        ((vectorp value) (vconcat (mapcar #'romacs-agent-operations--record value)))
        (t value)))

(defun romacs-agent-operations--args (op args)
  "Return checked positional arguments for OP from ARGS."
  (let ((spec (plist-get op :args)))
    (maphash (lambda (k _)
               (unless (or (member k '("instance" "action")) (assq (intern-soft k) spec))
                 (user-error "Unexpected argument %s" k))) args)
    (cl-loop for (arg type) in spec for key = (symbol-name arg)
             for v = (gethash key args :absent)
             collect
             (cond ((eq v :absent)
                    (when (memq arg (plist-get op :required)) (user-error "Missing argument %s" key)))
                   ((and (eq type 'string) (stringp v)) v)
                   ((and (eq type 'symbol) (stringp v))
                    (cond ((not (string-empty-p v)) (intern v))
                          ((memq arg (plist-get op :required)) (user-error "%s needs a symbol name" key))))
                   ((and (eq type 'integer) (integerp v)) v)
                   ((and (eq type 'boolean) (memq v '(t :false))) (eq v t))
                   ((and (eq type 'record) (hash-table-p v)) (romacs-agent-operations--record v))
                   ((and (vectorp v) (pcase type ('strings (cl-every #'stringp v)) ('numbers (cl-every #'numberp v))
                                            ('records (cl-every #'hash-table-p v))))
                    (mapcar #'romacs-agent-operations--record v))
                   (t (user-error "%s must be %s" key type))))))

(defun romacs-agent-operations--json (value)
  "Encode VALUE, including nested records and lists of records."
  (cond ((keywordp (car-safe value))
         (cl-loop for (key v) on value by #'cddr
                  append (list key (romacs-agent-operations--json v))))
        ((or (consp value) (vectorp value)) (vconcat (mapcar #'romacs-agent-operations--json value)))
        ((null value) :null)
        ((memq value '(t :null :false)) value)
        ((symbolp value) (symbol-name value))
        (t value)))

(defun romacs-agent-operations--usage (entry)
  "Describe ENTRY from the first paragraph of its function documentation."
  (let* ((inhibit-interaction t) (op (cdr entry)) (fn (plist-get op :function))
         (doc (or (ignore-errors (car (split-string (documentation fn t) "\n\n"))) "")))
    (format "%s(%s)%s" (car entry)
            (mapconcat (lambda (arg) (format (if (memq (car arg) (plist-get op :required)) "%s" "%s?") (car arg)))
                       (plist-get op :args) ", ")
            (if (string-blank-p doc) "" (concat ": " (string-clean-whitespace doc))))))

(defun romacs-agent-operations--attempt (op args)
  "Call OP with ARGS and advance a waiting request once per poll."
  (let* ((wait (plist-get op :wait)) (ask (or (car-safe wait) wait)) (stop (car-safe (cdr-safe wait)))
         (paged (and (plist-get op :reads) (assq 'limit (plist-get op :args)))) (delay 0.005) request)
    (cl-labels
        ((start () (setq request (apply (plist-get op :function) (romacs-agent-operations--args op args))))
         (later (seconds)
           (setq delay seconds)
           (romacs-mcp-deferred-retime (+ (float-time) delay))
           nil)
         (poll ()
           (let* ((inhibit-interaction t) (answer (if ask (funcall ask request) request)))
             (if (and ask (eq (plist-get answer :state) 'running))
                 (later (min 0.05 (* 2 delay)))
               (setq request nil)
               (let ((reply (romacs-agent-operations--json answer)))
                 (if (or (not paged) (romacs-agent-page-fits-p reply)) (list reply)
                   (let* ((items (plist-get answer :items))
                          (n (or (plist-get answer :count) (and items (length items)) (gethash "limit" args))))
                     (unless (integerp n) (user-error "Paged read needs :count or :items"))
                     (setq n (min n (gethash "limit" args n)))
                     (when (<= n 1) (user-error "A single record exceeds the MCP output limit"))
                     (puthash "limit" (/ n 2) args)
                     (start)
                     (later 0.005)))))))
         (cancel ()
           (let ((inhibit-interaction t)) (when (and request stop) (funcall stop request)))))
      (start)
      (or (and (not ask) (car (poll)))
          (romacs-mcp-defer #'poll (+ (float-time) delay) #'cancel)))))

(defun romacs-agent-operations--call (ops arguments)
  "Run only a visible action in OPS with ARGUMENTS."
  (let* ((inhibit-interaction t)
         (name (gethash "action" arguments)) (entry (assoc name ops)))
    (unless entry
      (user-error "Choose an action: %s" (mapconcat #'car ops ", ")))
    (condition-case err
        (romacs-agent-operations--attempt (cdr entry) (copy-hash-table arguments))
      (inhibited-interaction (user-error "%s tried to prompt: %s" name (error-message-string err)))
      (user-error (user-error "%s. %s" (error-message-string err) (romacs-agent-operations--usage entry))))))

(defun romacs-agent-operations--help (tool ops &optional args)
  "Describe TOOL's OPS, or just the requested action in ARGS."
  (if-let* (((hash-table-p args)) (entry (assoc (gethash "action" args) ops)))
      (romacs-agent-operations--usage entry)
    (format "%s actions: %s.\n%s" tool (mapconcat #'car ops ", ")
            (mapconcat #'romacs-agent-operations--usage ops "\n"))))

(declare-function romacs-agent-rows-define "romacs-agent-rows" (name &rest renderer))
(declare-function romacs-agent-rows--json "romacs-agent-rows-output" (output))
(declare-function romacs-agent-rows--said "romacs-agent-rows-output" (table key))
(declare-function romacs-agent-rows--field "romacs-agent-rows-output" (table key))

(defun romacs-agent-operations--row (subject input &optional output)
  "Summarize SUBJECT, INPUT and optional OUTPUT without exposing the paging cursor."
  (let* ((action (romacs-agent-rows--field input "action"))
         (reply (romacs-agent-rows--json output))
         (items (and reply (gethash "items" reply)))
         (detail (or (romacs-agent-rows--said input "query")
                     (romacs-agent-rows--said reply "title")
                     (romacs-agent-rows--said input "title")
                     (romacs-agent-rows--said input "id"))))
    (concat subject " " action
            (when detail (concat " · " (string-clean-whitespace detail)))
            (when (vectorp items)
              (format " · %d item%s" (length items) (if (= (length items) 1) "" "s"))))))

(defun romacs-agent-operations--body (_input output)
  "Show titles and places from OUTPUT as plain text."
  (when-let* ((reply (romacs-agent-rows--json output))
              (items (gethash "items" reply (vector reply)))
              ((vectorp items)))
    (mapconcat (lambda (item)
                 (string-join (delq nil (list (romacs-agent-rows--field item "title")
                                              (romacs-agent-rows--field item "place")))
                              " · "))
               items "\n")))

(defun romacs-agent-operations--tool (tool ops)
  "TOOL of OPS, as `romacs-mcp-tools' has one."
  (let ((help (apply-partially #'romacs-agent-operations--help tool ops)))
    (list tool :description help :usage help
          :schema (romacs-mcp--schema (cons '("instance" . "string") (romacs-agent-operations--properties ops)) '("action"))
          :handler (lambda (arguments)
                     (romacs-mcp-check-instance arguments)
                     (romacs-agent-operations--call ops arguments))
          :annotations (when (cl-every (lambda (entry) (plist-get (cdr entry) :reads)) ops)
                         (romacs-mcp--object "readOnlyHint" t)))))

(defun romacs-agent-operations-tools ()
  "A tool for each subject, from the operations as they are now."
  (cl-loop for (subject . all) in (operation-groups) for tool = (symbol-name subject)
           for ops = (if romacs-mcp-full-access all
                       (cl-remove-if (lambda (entry) (plist-get (cdr entry) :runs)) all))
           when (and ops (not (assoc tool romacs-mcp-tools)))
           collect (romacs-agent-operations--tool tool ops)))

(defvar romacs-agent-rows)

(defun romacs-agent-operations--rows ()
  "Report conflicting subjects and give new subjects their chat rows."
  (dolist (group (operation-groups))
    (let ((tool (symbol-name (car group))))
      (if (assoc tool romacs-mcp-tools)
          (message "Ignoring operation subject %s: a tool already has that name" tool)
        (when (and (featurep 'romacs-agent-rows) (not (gethash tool romacs-agent-rows)))
          (let ((row (apply-partially #'romacs-agent-operations--row tool)))
            (romacs-agent-rows-define tool :row row :ended row :body #'romacs-agent-operations--body)))))))

(setq romacs-mcp-tool-source #'romacs-agent-operations-tools)
(add-hook 'operation-change-hook #'romacs-mcp--tools-changed)
(add-hook 'operation-change-hook #'romacs-agent-operations--rows)
(romacs-mcp--tools-changed)
(romacs-agent-operations--rows)
(unless (featurep 'romacs-agent-rows)
  (with-eval-after-load 'romacs-agent-rows (romacs-agent-operations--rows)))

(provide 'romacs-agent-operations)
;;; romacs-agent-operations.el ends here
