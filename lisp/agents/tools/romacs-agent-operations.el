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
  "Combine OPS' arguments, which agree on the type of each name."
  (let ((seen (make-hash-table))
        (properties (list (cons "action" (romacs-mcp--object "type" "string"
                                                              "enum" (vconcat (mapcar #'car ops)))))))
    (dolist (entry ops)
      (pcase-dolist (`(,arg ,type) (plist-get (cdr entry) :args))
        (unless (gethash arg seen)
          (puthash arg t seen)
          (push (cons (symbol-name arg) (romacs-agent-operations--type type)) properties))))
    (nreverse properties)))

(defun romacs-agent-operations--value (value &optional arguments)
  "Decode VALUE as plists.  Only top-level ARGUMENTS use Lisp booleans.
Keep JSON false and arrays in records so they can be returned unchanged."
  (cond ((hash-table-p value)
         (let (pairs)
           (maphash (lambda (k v)
                      (push (intern (concat ":" k)) pairs)
                      (push (cond ((and arguments (eq v :false)) nil)
                                  ((and arguments (vectorp v) (> (length v) 0))
                                   (mapcar #'romacs-agent-operations--value v))
                                  (t (romacs-agent-operations--value v))) pairs)) value)
           (nreverse pairs)))
        ((vectorp value) (vconcat (mapcar #'romacs-agent-operations--value value)))
        (t value)))

(defun romacs-agent-operations--json (value)
  "Encode VALUE, including nested records and lists of records."
  (cond ((keywordp (car-safe value))
         (let ((object (romacs-mcp--object)))
           (cl-loop for (key v) on value by #'cddr
                    do (puthash (substring (symbol-name key) 1) (romacs-agent-operations--json v) object))
           object))
        ((or (consp value) (vectorp value)) (vconcat (mapcar #'romacs-agent-operations--json value)))
        ((null value) :null)
        ((memq value '(t :null :false)) value)
        ((symbolp value) (symbol-name value))
        (t value)))

(defun romacs-agent-operations--attempt (subject name op args)
  "Run OP of SUBJECT with ARGS.  Poll once per turn until NAME finishes.
Only reads taking a limit can be repeated to fit a smaller page."
  (let* ((wait (plist-get op :wait))
         (ask (or (car-safe wait) wait))
         (stop (car-safe (cdr-safe wait)))
         (paged (and (plist-get op :reads) (assq 'limit (plist-get op :args))))
         (request (operation-call subject name args)))
    (cl-labels
        ((poll ()
           (let ((inhibit-interaction t))
             (condition-case err
                 (let ((answer (if ask (funcall ask request) request)))
                   (unless (and ask (eq (plist-get answer :state) 'running))
                     (setq request nil)
                     (let ((reply (romacs-agent-operations--json answer)))
                       (if (or (not paged) (romacs-agent-page-fits-p reply)) (list reply)
                         (let* ((limit (plist-get args :limit))
                                (n (or (plist-get answer :count) limit)))
                           (when (and limit n) (setq n (min limit n)))
                           (unless (and (integerp n) (> n 1))
                             (user-error "A single record exceeds the MCP output limit"))
                           (setq args (plist-put args :limit (/ n 2))
                                 request (operation-call subject name args))
                           nil)))))
               (inhibited-interaction (user-error "%s tried to prompt: %s" name (error-message-string err))))))
         (cancel ()
           (let ((inhibit-interaction t))
             (when (and request stop) (funcall stop request)))))
      (or (and (not ask) (car (poll)))
          (romacs-mcp-defer (lambda ()
                              (or (poll) (progn (romacs-mcp-deferred-retime (+ (float-time) 0.005)) nil)))
                            (+ (float-time) 0.005) #'cancel)))))

(defun romacs-agent-operations--call (subject arguments)
  "Run only a visible action of SUBJECT, using ARGUMENTS."
  (let* ((inhibit-interaction t)
         (name (gethash "action" arguments))
         (ops (cdr (assq subject operations)))
         (op (cdr (assoc name ops)))
         (args (copy-hash-table arguments)))
    (when (or (not op) (and (plist-get op :runs) (not romacs-mcp-full-access)))
      (unless romacs-mcp-full-access
        (setq ops (cl-remove-if (lambda (entry) (plist-get (cdr entry) :runs)) ops)))
      (user-error "Choose a %s action: %s" subject (mapconcat #'car ops ", ")))
    (remhash "instance" args)
    (remhash "action" args)
    (condition-case err
        (romacs-agent-operations--attempt subject name op (romacs-agent-operations--value args t))
      (inhibited-interaction (user-error "%s tried to prompt: %s" name (error-message-string err))))))

(defun romacs-agent-operations--install (subject ops)
  "Register SUBJECT's OPS and return the new entry."
  (let* ((tool (symbol-name subject))
         (help (mapconcat (lambda (entry) (operation-usage (car entry) (cdr entry))) ops "\n")))
    (romacs-mcp-register-instance-tool tool help (romacs-agent-operations--properties ops)
      '("action") (lambda (arguments) (romacs-agent-operations--call subject arguments))
      (when (cl-every (lambda (entry) (plist-get (cdr entry) :reads)) ops)
        (romacs-mcp--object "readOnlyHint" t)))
    (let ((entry (assoc tool romacs-mcp-tools)))
      (setcdr entry (plist-put (cdr entry) :usage
                               (lambda (args)
                                 (if-let* (((hash-table-p args)) (action (assoc (gethash "action" args) ops)))
                                     (operation-usage (car action) (cdr action))
                                   help))))
      entry)))

(defun romacs-agent-operations--register (subject)
  "Generate the full and, if different, restricted tool for SUBJECT."
  (let* ((ops (reverse (cdr (assq subject operations))))
         (safe (cl-remove-if (lambda (entry) (plist-get (cdr entry) :runs)) ops))
         (entry (romacs-agent-operations--install subject ops)))
    (unless (equal ops safe)
      (let ((romacs-mcp-tools nil))
        (setcdr entry (plist-put (cdr entry) :restricted
                                 (and safe (romacs-agent-operations--install subject safe))))))
    (when (featurep 'romacs-agent-rows) (romacs-agent-operations--rows subject))))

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

(defun romacs-agent-operations--rows (subject)
  "Display SUBJECT's calls in chat."
  (let* ((name (symbol-name subject))
         (row (apply-partially #'romacs-agent-operations--row name)))
    (romacs-agent-rows-define name :row row :ended row :body #'romacs-agent-operations--body)))

(with-eval-after-load 'romacs-agent-rows
  (dolist (group operations) (romacs-agent-operations--rows (car group))))

(add-hook 'operation-change-hook #'romacs-agent-operations--register)
(dolist (group operations) (romacs-agent-operations--register (car group)))

(provide 'romacs-agent-operations)
;;; romacs-agent-operations.el ends here
