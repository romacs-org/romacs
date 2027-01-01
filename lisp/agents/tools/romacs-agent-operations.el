;;; romacs-agent-operations.el --- One tool per operation subject -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Each subject owns one tool.  Register its schema when declarations change,
;; so listing tools neither loads the owners nor walks the registry.  The
;; transport owns wire limits and cancellation, the operation owns its state.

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
                   ((and (eq type 'integer) (integerp v)) v)
                   ((and (eq type 'boolean) (memq v '(t :false))) (eq v t))
                   ((and (eq type 'record) (hash-table-p v)) (romacs-agent-operations--record v))
                   ((and (vectorp v) (pcase type ('strings (cl-every #'stringp v)) ('numbers (cl-every #'numberp v))
                                            ('records (cl-every #'hash-table-p v))))
                    (or (mapcar #'romacs-agent-operations--record v) []))
                   (t (user-error "%s must be %s" key type))))))

(defun romacs-agent-operations--json (value)
  "Encode VALUE, including nested records and lists of records."
  (cond ((keywordp (car-safe value))
         (cl-loop for (key v) on value by #'cddr
                  append (list key (romacs-agent-operations--json (if (eq key :items) (or v []) v)))))
        ((or (consp value) (vectorp value)) (vconcat (mapcar #'romacs-agent-operations--json value)))
        ((null value) :false)
        ((memq value '(t :null :false)) value)
        ((symbolp value) (symbol-name value))
        (t value)))

(defun romacs-agent-operations--usage (entry)
  "Describe ENTRY from the first paragraph of its function documentation."
  (let* ((op (cdr entry)) (fn (plist-get op :function))
         (doc (car (split-string (or (and (fboundp fn) (documentation fn t)) "") "\n\n")))
         (choices (get fn 'operation-choices))
         (names (and choices (mapcar (lambda (x) (symbol-name (car x))) (symbol-value (cdr choices))))))
    (format "%s(%s): %s%s" (car entry)
            (mapconcat (lambda (arg) (format (if (memq (car arg) (plist-get op :required)) "%s" "%s?") (car arg)))
                       (plist-get op :args) ", ")
            (string-clean-whitespace doc)
            (if names (format " %s: %s." (car choices)
                              (if (cdr names) (concat (string-join (butlast names) ", ") " or " (car (last names)))
                                (car names))) ""))))

(defun romacs-agent-operations--attempt (op args)
  "Call OP with ARGS and advance a waiting request once per poll."
  (let* ((wait (plist-get op :wait)) (ask (or (car-safe wait) wait)) (stop (car-safe (cdr-safe wait)))
         (read (plist-get op :reads)) (paged (and read (assq 'limit (plist-get op :args)))) request)
    (cl-labels
        ((start () (setq request (apply (plist-get op :function) (romacs-agent-operations--args op args))))
         (poll ()
           (let* ((inhibit-interaction t) (answer (if ask (funcall ask request) request)))
             (unless (and ask (eq (plist-get answer :state) 'running))
               (setq request nil)
               (let ((reply (if answer (romacs-agent-operations--json answer) [])))
                 (if (or (not paged) (romacs-agent-page-fits-p reply)) (list reply)
                   (let* ((items (plist-get answer :items))
                          (n (or (plist-get answer :count) (and items (length items)) (gethash "limit" args))))
                     (unless (integerp n) (user-error "Paged read needs :count or :items"))
                     (setq n (min n (gethash "limit" args n)))
                     (when (<= n 1) (user-error "A single record exceeds the MCP output limit"))
                     (puthash "limit" (/ n 2) args)
                     (start) nil))))))
         (cancel ()
           (let ((inhibit-interaction t)) (when (and request stop) (funcall stop request)))))
      (start)
      (or (and (not ask) (car (poll)))
          (if read
              (romacs-mcp-defer (lambda () (romacs-mcp-deferred-retime (+ (float-time) 0.005)) (poll))
                                (+ (float-time) 0.005) #'cancel)
            (romacs-mcp-defer #'poll nil #'cancel))))))

(defun romacs-agent-operations--call (ops arguments)
  "Run only a visible action in OPS with ARGUMENTS."
  (let* ((inhibit-interaction t)
         (name (gethash "action" arguments)) (entry (assoc name ops)))
    (unless (and entry (or romacs-mcp-full-access (not (plist-get (cdr entry) :runs))))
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
(declare-function romacs-agent-rows--field "romacs-agent-rows-output" (table key))

(defun romacs-agent-operations--row (subject input &optional output)
  "Summarize SUBJECT, INPUT and optional OUTPUT without exposing the paging cursor."
  (let* ((action (romacs-agent-rows--field input "action"))
         (reply (romacs-agent-rows--json output))
         (items (and reply (gethash "items" reply)))
         (detail (or (romacs-agent-rows--field input "query")
                     (romacs-agent-rows--field reply "title")
                     (romacs-agent-rows--field input "title")
                     (romacs-agent-rows--field input "id"))))
    (concat subject " " action
            (unless (string-blank-p (or detail "")) (concat " · " (string-clean-whitespace detail)))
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

(cl-defun romacs-agent-operations--register (subject &optional (access romacs-mcp-full-access))
  "Regenerate SUBJECT, respecting ACCESS when a watcher supplies the new value."
  (with-demoted-errors "Cannot register operation: %S"
    (let* ((tool (symbol-name subject)) (old (assoc tool romacs-mcp-tools))
           (ops (cdr (assq subject (operation-groups)))))
      (when (and old (not (plist-get (cdr old) :usage))) (error "Tool %s is already registered" tool))
      (setq ops (cl-loop for entry in ops for fn = (plist-get (cdr entry) :function)
                         if (not (fboundp fn)) do (message "Missing operation %s" fn)
                         else if (or access (not (plist-get (cdr entry) :runs))) collect entry))
      (if (not ops)
          (when old (setq romacs-mcp-tools (delq old romacs-mcp-tools)) (romacs-mcp--tools-changed))
        (let ((help (apply-partially #'romacs-agent-operations--help tool ops)))
          (romacs-mcp-register-instance-tool tool help (romacs-agent-operations--properties ops)
            '("action") (apply-partially #'romacs-agent-operations--call ops)
            (when (cl-every (lambda (entry) (plist-get (cdr entry) :reads)) ops)
              (romacs-mcp--object "readOnlyHint" t)))
          (setf (plist-get (cdr (assoc tool romacs-mcp-tools)) :usage) help))
        (with-eval-after-load 'romacs-agent-rows
          (let ((row (apply-partially #'romacs-agent-operations--row tool)))
            (romacs-agent-rows-define tool :row row :ended row :body #'romacs-agent-operations--body)))))))

(defun romacs-agent-operations--access (value)
  "Refresh subjects with executable operations for the new VALUE."
  (dolist (group (operation-groups))
    (when (cl-some (lambda (entry) (plist-get (cdr entry) :runs)) (cdr group))
      (romacs-agent-operations--register (car group) value))))

(add-hook 'romacs-mcp-access-hook #'romacs-agent-operations--access)
(add-hook 'operation-change-hook #'romacs-agent-operations--register)
(dolist (group (operation-groups)) (romacs-agent-operations--register (car group)))

(provide 'romacs-agent-operations)
;;; romacs-agent-operations.el ends here
