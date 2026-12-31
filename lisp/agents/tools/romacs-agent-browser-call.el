;;; romacs-agent-browser-call.el --- One deferred browser call  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The peer owns cancellation and the alarm.  Each poll checks the same
;; ticket until a wake or the absolute deadline yields an answer.

;;; Code:

(require 'romacs-mcp)
(require 'romacs-agent-browser-wait)

(declare-function romacs-browser-send "romacs-browser" (page method params))
(declare-function romacs-browser-take-reply "romacs-browser" (ticket))
(declare-function romacs-browser-cancel "romacs-browser" (ticket))
(defvar romacs-browser-replies-ready-hook)

(add-hook 'romacs-browser-replies-ready-hook #'romacs-mcp-deferred-wake)

(defun romacs-agent-browser--call (page method params timeout &optional finish)
  "Defer METHOD with PARAMS on PAGE for up to TIMEOUT seconds.
Apply FINISH to the decoded reply, or return the reply itself."
  (let ((end (+ (float-time) timeout)) ticket json)
    (romacs-agent-browser--after-acts
     (list page) end
     (lambda ()
       (condition-case nil
           (progn
             ;; Start only after the peer owns cleanup.  Publish the ticket
             ;; and save a taken answer before allowing quit.
             (let ((inhibit-quit t))
               (unless (or ticket json)
                 (setq ticket (romacs-browser-send page method params)))
               (when (and ticket (setq json (romacs-browser-take-reply ticket)))
                 (setq ticket nil)
                 ;; A nonlocal exit from FINISH will retry this poll.
                 (romacs-mcp-deferred-retime (float-time))))
             (cond (json (let ((reply (json-parse-string json :object-type 'hash-table
                                                         :null-object :null :false-object :false)))
                           (list (if finish (funcall finish reply) reply))))
                   ((>= (float-time) end) (error "Timed out waiting for the browser"))
                   (t (romacs-mcp-deferred-retime end) nil)))
         (romacs-browser-asking
          (user-error "A page question interrupted this call. No result is available. Check for effects before retrying."))))
     (lambda () (when ticket (romacs-browser-cancel (prog1 ticket (setq ticket nil))))))))

(defun romacs-agent-browser--picture (page reply)
  "Write PAGE's decoded PNG from REPLY, removing a partial file on failure."
  (let* ((data (gethash "data" reply))
         (png (and (stringp data) (base64-decode-string data)))
         (coding-system-for-write 'binary)
         file done)
    (unless (and png (string-prefix-p (unibyte-string 137 80 78 71 13 10 26 10) png))
      (error "The page gave no PNG picture"))
    (unwind-protect
        (progn
          (let ((inhibit-quit t)) (setq file (make-temp-file "romacs-web-" nil ".png")))
          (write-region png nil file nil 'silent)
          (setq done (romacs-mcp--object "page" page "path" file)))
      (when (and file (not done)) (delete-file file)))))

(defun romacs-agent-browser--exception (details)
  "Prefer a script error's stack, then its actual thrown value, in DETAILS."
  (let ((ex (gethash "exception" details)))
    (or (and (hash-table-p ex)
             (or (gethash "description" ex)
                 (pcase (gethash "value" ex 'missing)
                   ('missing (gethash "unserializableValue" ex))
                   ('t "true")
                   (:false "false")
                   (:null "null")
                   (value value))))
        (gethash "text" details))))

(defun romacs-agent-browser--eval-answer (reply)
  "Return the script value from REPLY or report what the script threw."
  (let ((thrown (gethash "exceptionDetails" reply))
        (result (gethash "result" reply)))
    (when thrown (user-error "The script threw: %s" (romacs-agent-browser--exception thrown)))
    (romacs-mcp--object "value" (or (gethash "unserializableValue" result) (gethash "value" result :null)))))

(provide 'romacs-agent-browser-call)
;;; romacs-agent-browser-call.el ends here
