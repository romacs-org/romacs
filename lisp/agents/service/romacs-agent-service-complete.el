;;; romacs-agent-service-complete.el --- Draft completion over RPC  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Answer completion requests without creating or attaching a session.
;; Keep live references on the peer and validate them when selected.

;;; Code:

(require 'romacs-agent-service-peer)
(require 'romacs-agent-complete-engine)

(cl-defstruct (romacs-agent-service--completion
               (:constructor romacs-agent-service--completion-make) (:copier nil))
  "One peer's discovery scope and live references, including the last
finished batch while a new query is pending."
  key state refs pending)

(defun romacs-agent-service--drop-completion (peer &optional id)
  (when-let* ((context (romacs-agent-service--peer-completion peer))
              ((or (null id) (equal id (car (romacs-agent-service--completion-key context))))))
    (setf (romacs-agent-service--peer-completion peer) nil)
    (romacs-agent-complete-dispose (romacs-agent-service--completion-state context))))

(defun romacs-agent-service--completion-skills (peer id)
  "Return server-discovered skills for PEER's draft in session ID."
  (when-let* ((context (romacs-agent-service--peer-completion peer))
              ((equal id (car (romacs-agent-service--completion-key context)))))
    (romacs-agent-skills-known (romacs-agent-service--completion-state context))))

(defun romacs-agent-service--completion-context (peer session)
  (let ((key (list (romacs-agent-id session) (romacs-agent-cwd session)
                   (romacs-agent-harness session) (romacs-agent-provider session)
                   (romacs-agent-config-dir session)))
        (old (romacs-agent-service--peer-completion peer)))
    (if (and old (equal key (romacs-agent-service--completion-key old)))
        old
      (romacs-agent-service--drop-completion peer)
      (setf (romacs-agent-service--peer-completion peer)
            (romacs-agent-service--completion-make
             :key key :state (romacs-agent-complete-state-create))))))

(defun romacs-agent-service--completion-session (params)
  (let ((id (gethash "id" params))
        (cwd (gethash "cwd" params))
        (provider (gethash "provider" params)))
    (cond
     ((and (stringp id) (not cwd) (not provider))
      (romacs-agent-service--read-session id))
     ((and (not id) (stringp cwd) (string-prefix-p "/" cwd)
           (not (file-remote-p cwd)) (file-directory-p cwd)
           (or (null provider) (and (stringp provider) (not (string-empty-p provider)))))
      (condition-case err
          (let ((instance (romacs-agent--start-instance provider)))
            (romacs-agent--make :cwd (expand-file-name cwd)
                                :provider (plist-get instance :name)
                                :harness (plist-get instance :harness)
                                :config-dir (romacs-agent--config-dir instance)))
        (user-error (romacs-agent-service--fail -32602 "bad-params" (error-message-string err)))))
     (t (romacs-agent-service--fail -32602 "bad-params" "Expected id or local absolute cwd and optional provider")))))

(defun romacs-agent-service--completion-facts (session params)
  (let ((pickers (gethash "pickers" params)))
    (list :draft (null (romacs-agent-id session))
          :indexed (and (romacs-agent-id session) (not (romacs-agent-loaded (romacs-agent-id session))))
          :pickers (and (vectorp pickers) (append pickers nil))
          :at-start (eq t (gethash "atStart" params))
          :at-end (eq t (gethash "atEnd" params))
          :line-start (eq t (gethash "lineStart" params))
          :has-directive (eq t (gethash "hasDirective" params))
          :has-native-images (eq t (gethash "hasNativeImages" params))
          :appends-text (eq t (gethash "appendsText" params)))))

(defun romacs-agent-service--completion-resolve (context token)
  (let ((entry (or (assoc token (romacs-agent-service--completion-refs context))
                   (assoc token (romacs-agent-service--completion-pending context)))))
    (unless (and entry (not (romacs-agent-service--expired-p entry)))
      (romacs-agent-service--fail -32017 "stale" "Query the buffer again"))
    (let ((text (condition-case err (funcall (cddr entry))
                  (user-error (romacs-agent-service--fail -32017 "stale" (error-message-string err))))))
      (unless (and (stringp text) (<= (string-bytes (json-serialize text)) 65536))
        (romacs-agent-service--fail -32017 "stale" "Buffer reference unavailable or too large"))
      (romacs-agent-rpc-object "insert" text))))

(defun romacs-agent-service--completion-item (text description action)
  (let ((item (romacs-agent-rpc-object "text" text "description"
                                       (substring description 0 (min 512 (length description))))))
    (cond ((stringp action) (puthash "picker" action item))
          ((eq action 'fetch) (puthash "fetch" t item))
          ((functionp action) (puthash "ref" (romacs-agent--uuid) item)))
    item))

(defun romacs-agent-service--completion-items (context rows pending)
  (let ((budget romacs-agent-service--unit-budget)
        (now (float-time)) items refs)
    (pcase-dolist (`(,text ,description ,action . ,_) (seq-take rows 64))
      (when (<= (string-bytes text) 65536)
        (let* ((item (romacs-agent-service--completion-item text (or description "") action))
               (size (1+ (string-bytes (json-serialize item)))))
          (when (<= size (min 65536 budget))
            (cl-decf budget size)
            (push item items)
            (when-let* ((token (gethash "ref" item)))
              (push (cons token (cons now action)) refs))))))
    (when refs
      (if pending
          (setf (romacs-agent-service--completion-pending context)
                (seq-take (append refs (romacs-agent-service--completion-pending context)) 128))
        (setf (romacs-agent-service--completion-refs context)
              (seq-take (append refs (romacs-agent-service--completion-refs context)) 128))))
    (vconcat (nreverse items))))

(defun romacs-agent-service--complete (rpc params)
  "Answer a negotiated `agents/complete' query, fetch or live reference."
  (let ((peer (romacs-agent-rpc-data rpc))
        (trigger (gethash "trigger" params))
        (query (gethash "query" params))
        (resolve (gethash "resolve" params))
        (fetch (gethash "fetch" params)))
    (unless (romacs-agent-service--peer-complete-p peer)
      (romacs-agent-service--fail -32013 "unsupported" "Negotiate complete at hello"))
    (unless (and (member trigger '("/" "@" "$" "#")) (stringp query) (< (length query) 512)
                 (or (null resolve) (and (equal trigger "@") (stringp resolve)))
                 (or (null fetch) (and (equal trigger "#") (eq fetch t))))
      (romacs-agent-service--fail -32602 "bad-params" "Invalid completion request"))
    (let* ((session (romacs-agent-service--completion-session params))
           (context (romacs-agent-service--completion-context peer session))
           (state (romacs-agent-service--completion-state context))
           (char (aref trigger 0)))
      (if resolve
          (romacs-agent-service--completion-resolve context resolve)
        (when fetch (romacs-agent-complete-fetch session state))
        (let* ((facts (romacs-agent-service--completion-facts session params))
               (rows (romacs-agent-complete-query session char query state facts))
               (pending (romacs-agent-complete-pending-p state char))
               (error-text (romacs-agent-complete-error state char))
               (items (romacs-agent-service--completion-items context rows pending))
               (reply (romacs-agent-rpc-object "items" items)))
          (when pending (puthash "pending" t reply))
          (when error-text
            (puthash "error" (substring error-text 0 (min 1024 (length error-text))) reply))
          reply)))))

(provide 'romacs-agent-service-complete)
;;; romacs-agent-service-complete.el ends here
