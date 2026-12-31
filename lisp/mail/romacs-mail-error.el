;;; romacs-mail-error.el --- What a mail request that failed is told -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; An error is what the daemon answers, or the same made here.  A reader
;; hears of each cause once, however many of its requests fail of it.

;;; Code:

(require 'romacs-agent-rpc)
(require 'romacs-mail-look)

(defun romacs-mail--error (kind message)
  "Construct a synthetic JSON-RPC error hash table with KIND and MESSAGE."
  (romacs-agent-rpc-object
   "code" -32603 "message" message
   "data" (romacs-agent-rpc-object "kind" kind)))

(defun romacs-mail-error-kind (err)
  "The `kind' of ERR, a request's error, or nil."
  (and (hash-table-p err) (hash-table-p (gethash "data" err)) (gethash "kind" (gethash "data" err))))

(defvar-local romacs-mail-reader-errors nil
  "When local, the causes this reader has heard.")
(defvar romacs-mail--announced nil)

(defun romacs-mail-report-error (err)
  "Tell this reader once per cause, counting connection announcements."
  (let* ((text (romacs-mail-error-text err))
         (cause (cons (romacs-mail-error-kind err) text)))
    (unless (member cause romacs-mail-reader-errors)
      (when (local-variable-p 'romacs-mail-reader-errors) (push cause romacs-mail-reader-errors))
      (unless (eq err romacs-mail--announced)
        (romacs-mail--notify text 'error)))))

(defun romacs-mail--fail-callbacks (callbacks err &optional announced)
  "Invoke CALLBACKS with nil and ERR, already shown if ANNOUNCED."
  (let ((romacs-mail--announced (and announced err)))
    (dolist (cb callbacks)
      (when (functionp cb)
        (ignore-errors (funcall cb nil err))))))

(provide 'romacs-mail-error)
;;; romacs-mail-error.el ends here
