;;; romacs-agent-driver.el --- Shared helpers for harness drivers -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure wire, approval and mode helpers shared by harness drivers
;; (`romacs-agent-claude', `romacs-agent-codex', `romacs-agent-agy', and
;; future harnesses).

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-record)
(require 'romacs-mcp)

;;; JSON-RPC wire helpers

(defun romacs-agent-driver-rpc-request (method number params &optional version)
  "Build a JSON-RPC request for METHOD with PARAMS, keyed by NUMBER.
When VERSION is non-nil (e.g. \"2.0\"), include a \"jsonrpc\" field."
  (let ((obj (romacs-mcp--object "id" (format "%s:%d" method number)
                                 "method" method "params" params)))
    (when version (puthash "jsonrpc" version obj))
    obj))

(defun romacs-agent-driver-rpc-notification (method params &optional version)
  "Build a JSON-RPC notification for METHOD with PARAMS.
When VERSION is non-nil (e.g. \"2.0\"), include a \"jsonrpc\" field."
  (let ((obj (romacs-mcp--object "method" method "params" params)))
    (when version (puthash "jsonrpc" version obj))
    obj))

(defun romacs-agent-driver-rpc-method (id)
  "Return the method name carried by request ID (\"METHOD:NUMBER\"), or nil."
  (and (stringp id) (string-match "\\`\\([^:]+\\):[0-9]+\\'" id) (match-string 1 id)))

(defun romacs-agent-driver-rpc-error (object)
  "Return the error message of JSON-RPC OBJECT, or nil."
  (let ((err (romacs-agent--value (gethash "error" object))))
    (cond ((hash-table-p err) (or (romacs-agent--value (gethash "message" err)) "error"))
          ((stringp err) err))))

(defun romacs-agent-driver-rpc-error-code (object)
  "Return the integer error code of JSON-RPC OBJECT, or nil."
  (let ((err (romacs-agent--value (gethash "error" object))))
    (and (hash-table-p err) (integerp (gethash "code" err)) (gethash "code" err))))

(defun romacs-agent-driver-rpc-refuse (id method &optional version)
  "Build a JSON-RPC -32601 refusal response for server request ID and METHOD.
When VERSION is non-nil, include a \"jsonrpc\" field."
  (let ((obj (romacs-mcp--object
              "id" id
              "error" (romacs-mcp--object "code" -32601
                                          "message" (format "Romacs does not answer %s" method)))))
    (when version (puthash "jsonrpc" version obj))
    obj))

;;; Step lists

(defun romacs-agent-driver-steps (items key &optional note)
  "The `steps' event of ITEMS, a harness's list of the turn's steps, in a
list, or nil when it names none.  ITEMS is a vector of JSON objects, each
step's words under KEY.  NOTE is what the harness says of the list."
  (when-let* (((vectorp items))
              (steps (cl-loop for item across items
                              for text = (and (hash-table-p item) (gethash key item))
                              when (stringp text)
                              collect (list :text text
                                            :status (pcase (gethash "status" item)
                                                      ((or "completed" "done") "done")
                                                      ((or "in_progress" "inProgress") "doing")
                                                      (_ "todo"))))))
    (list (list :type 'steps :steps steps :note (and (stringp note) (not (string-blank-p note)) note)))))

;;; Approvals, owed lines, and modes

(defun romacs-agent-driver-approval-id (run wire)
  "Return the approval handle for WIRE request id in RUN."
  (format "%s:%s" (or run 0) wire))

(defun romacs-agent-driver-paid (owed test)
  "Return a handshake event dropping the first element of OWED matching TEST."
  (when-let* ((done (cl-find-if test owed)))
    (list (list :type 'handshake :state (list :owed (remove done owed))))))

(defun romacs-agent-driver-mode-kind (modes mode)
  "Look up canonical mode kind for MODE in static MODES table."
  (and (stringp mode) (listp modes) (plist-get (cdr (assoc mode modes)) :kind)))

(provide 'romacs-agent-driver)
;;; romacs-agent-driver.el ends here
