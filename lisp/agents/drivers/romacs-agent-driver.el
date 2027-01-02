;;; romacs-agent-driver.el --- Shared helpers for harness drivers -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Pure wire, approval and mode helpers shared by harness drivers
;; (`romacs-agent-claude', `romacs-agent-codex', `romacs-agent-agy', and
;; future harnesses).

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-drivers)
(require 'romacs-agent-record)
(require 'romacs-rpc)

;;; JSON-RPC wire helpers

(defun romacs-agent-driver-rpc-request (method key params &optional version)
  "Build a JSON-RPC request for METHOD with PARAMS, keyed by KEY.
When VERSION is non-nil (e.g. \"2.0\"), include a \"jsonrpc\" field."
  (let ((obj (romacs-rpc-object "id" (format "%s:%s" method key)
                                "method" method "params" params)))
    (when version (puthash "jsonrpc" version obj))
    obj))

(defun romacs-agent-driver-rpc-notification (method params &optional version)
  "Build a JSON-RPC notification for METHOD with PARAMS.
When VERSION is non-nil (e.g. \"2.0\"), include a \"jsonrpc\" field."
  (let ((obj (romacs-rpc-object "method" method "params" params)))
    (when version (puthash "jsonrpc" version obj))
    obj))

(defun romacs-agent-driver-rpc-method (id)
  "Return the method carried by request ID, a numbered call or a steer."
  (when (stringp id)
    (cond ((string-match "\\`\\([^:]+\\):[0-9]+\\'" id) (match-string 1 id))
          ((and (string-prefix-p "turn/steer:" id) (romacs-agent--uuid-p (substring id 11))) "turn/steer"))))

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
  (let ((obj (romacs-rpc-object
              "id" id
              "error" (romacs-rpc-object "code" -32601
                                         "message" (format "Romacs does not answer %s" method)))))
    (when version (puthash "jsonrpc" version obj))
    obj))

;;; Step lists

(defun romacs-agent-driver-steps (harness object field key &optional note)
  "Read HARNESS's turn steps from FIELD of OBJECT, or nil when it names none.
Each step has text under KEY. NOTE describes the list."
  (when-let* ((items (romacs-agent--required-field object field harness #'vectorp))
              (steps (cl-loop for item across items
                              for text = (romacs-agent--required-field item key harness)
                              when text
                              collect (list :text text
                                            :status (pcase (gethash "status" item)
                                                      ((or "completed" "done") "done")
                                                      ((or "in_progress" "inProgress") "doing")
                                                      (_ "todo"))))))
    (list (list :type 'steps :steps steps :note (and (stringp note) (not (string-blank-p note)) note)))))

;;; Approvals, owed lines, and modes

(defun romacs-agent-driver-whole-command-p (command directory cwd &rest fields)
  "Whether COMMAND alone describes the shell request in session directory CWD.
DIRECTORY is the requested working directory.  Each of FIELDS is a wire
object followed by the keys the driver knows add nothing to the command."
  (and (stringp command) (not (string-blank-p command))
       ;; Format controls can reorder a line.  Separators and zero-width
       ;; characters can make distinct commands read alike.
       (cl-loop for char across command
                always (or (<= ?\s char ?~)
                           (and (> (char-width char) 0)
                                (not (memq (get-char-code-property char 'bidi-class) '(R AL AN)))
                                ;; Hangul fillers and blank Braille can occupy visible columns.
                                (not (memq char '(#x115f #x1160 #x3164 #xffa0 #x2800)))
                                (not (memq (get-char-code-property char 'general-category)
                                           '(Cc Cf Cs Cn Co Mn Me Zs Zl Zp))))))
       (or (memq directory '(nil :null))
           (and (stringp directory) (stringp cwd)
                (equal (file-name-as-directory directory) (file-name-as-directory cwd))))
       (cl-loop for (object . keys) in fields
                always (and (hash-table-p object)
                            (cl-loop for key being the hash-keys of object using (hash-values value)
                                     always (or (memq value '(nil :null)) (member key keys)))))))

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
