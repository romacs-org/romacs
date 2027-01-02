;;; romacs-browser-cdp.el --- Deferred DevTools calls and reply helpers  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Deferred Chrome DevTools Protocol ticket polling, PNG screenshot
;; writing, and JavaScript evaluation exception formatting.  The caller
;; owns cancellation and the alarm; each poll checks the same ticket
;; until a wake or the absolute deadline yields an answer.

;;; Code:

(require 'romacs-rpc)
(require 'romacs-browser-wait)

(declare-function romacs-browser-send "romacs-browser" (page method params))
(declare-function romacs-browser-take-reply "romacs-browser" (ticket))
(declare-function romacs-browser-cancel "romacs-browser" (ticket))
(declare-function romacs-mcp-deferred-retime "romacs-mcp-peer" (deadline))
(declare-function romacs-mcp-deferred-wake "romacs-mcp-peer" ())
(defvar romacs-browser-replies-ready-hook)

(defun romacs-browser-cdp--wake ()
  "Wake deferred callers when a browser DevTools reply arrives."
  (when (fboundp 'romacs-mcp-deferred-wake) (romacs-mcp-deferred-wake)))

(add-hook 'romacs-browser-replies-ready-hook #'romacs-browser-cdp--wake)

(defun romacs-browser-cdp-call (page method params timeout &optional finish caller)
  "Defer METHOD with PARAMS on PAGE for up to TIMEOUT seconds for CALLER.
Apply FINISH to the decoded reply, or return the reply itself."
  (let ((end (+ (float-time) timeout)) ticket json)
    (romacs-browser-wait-after-acts
     (list page) end
     (lambda ()
       (condition-case nil
           (progn
             ;; Start only after the caller owns cleanup.  Publish the ticket
             ;; and save a taken answer before allowing quit.
             (let ((inhibit-quit t))
               (unless (or ticket json)
                 (setq ticket (romacs-browser-send page method params)))
               (when (and ticket (setq json (romacs-browser-take-reply ticket)))
                 (setq ticket nil)
                 ;; A nonlocal exit from FINISH will retry this poll.
                 (when (fboundp 'romacs-mcp-deferred-retime) (romacs-mcp-deferred-retime (float-time)))))
             (cond (json (let ((reply (json-parse-string json :object-type 'hash-table
                                                         :null-object :null :false-object :false)))
                           (list (if finish (funcall finish reply) reply))))
                   ((>= (float-time) end) (error "Timed out waiting for the browser"))
                   (t (when (fboundp 'romacs-mcp-deferred-retime) (romacs-mcp-deferred-retime end)) nil)))
         (romacs-browser-asking
          (user-error "A page question interrupted this call. No result is available. Check for effects before retrying."))))
     (lambda () (when ticket (romacs-browser-cancel (prog1 ticket (setq ticket nil)))))
     nil caller)))

(defun romacs-browser-cdp-picture (page reply)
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
          (setq done (romacs-rpc-object "page" page "path" file)))
      (when (and file (not done)) (delete-file file)))))

(defun romacs-browser-cdp-exception (details)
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

(defun romacs-browser-cdp-eval-answer (reply)
  "Return the script value from REPLY or report what the script threw."
  (let ((thrown (gethash "exceptionDetails" reply))
        (result (gethash "result" reply)))
    (when thrown (user-error "The script threw: %s" (romacs-browser-cdp-exception thrown)))
    (romacs-rpc-object "value" (or (gethash "unserializableValue" result) (gethash "value" result :null)))))

(provide 'romacs-browser-cdp)
;;; romacs-browser-cdp.el ends here
