;;; romacs-agent-mail-rows.el --- Chat rows for the mail MCP tools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Text-only chat row renderers for the `mail_*' MCP tools registered by
;; `romacs-agent-mail.el'.  Loaded lazily when `romacs-agent-rows' loads,
;; and never loads `romacs-mail'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-agent-rows)
(require 'romacs-agent-rows-output)

(defun romacs-agent-mail-rows--out (output key)
  "Return OUTPUT JSON object field KEY, or nil."
  (romacs-agent-rows--get (romacs-agent-rows--json output) key))

(defun romacs-agent-mail-rows--search-row (input)
  "Format starting row for `mail_search' INPUT."
  (let ((q (or (seq-some (lambda (k) (romacs-agent-rows--get input k)) '("query" "from" "subject" "text"))
               (and (eq (romacs-agent-rows--get input "unread") t) "unread")
               "*")))
    (romacs-agent-rows-format-summary "search mail" (cons q 56))))

(defun romacs-agent-mail-rows--search-ended (input output)
  "Format ended row for `mail_search' INPUT and OUTPUT."
  (let ((total (romacs-agent-mail-rows--out output "total"))
        (q (or (romacs-agent-mail-rows--out output "query")
               (romacs-agent-rows--get input "query") "*")))
    (romacs-agent-rows-format-summary "search mail" (cons q 44) (list :count total "thread"))))

(defun romacs-agent-mail-rows--read-row (input)
  "Format starting row for `mail_read' INPUT."
  (cond ((romacs-agent-rows--get input "thread") "read thread")
        ((romacs-agent-rows--get input "message") "read message")
        (t "read current mail")))

(defun romacs-agent-mail-rows--read-ended (_input output)
  "Format ended row for `mail_read' OUTPUT."
  (let* ((msgs (romacs-agent-mail-rows--out output "messages"))
         (rows (romacs-agent-mail-rows--out output "rows"))
         (vec (or (and (vectorp msgs) msgs) (and (vectorp rows) rows)))
         (subj (and vec (> (length vec) 0) (romacs-agent-rows--field (aref vec 0) "subject"))))
    (romacs-agent-rows-format-summary "read mail" (list :count (length vec) "message") (cons subj 42))))

(defun romacs-agent-mail-rows--tag-row (input)
  "Format starting row for `mail_tag' INPUT."
  (romacs-agent-rows-format-summary
   (if (eq (romacs-agent-rows--get input "dry_run") t) "preview tag mail" "tag mail")
   (romacs-agent-rows--field input "action")))

(defun romacs-agent-mail-rows--tag-ended (_input output)
  "Format ended row for `mail_tag' OUTPUT."
  (let ((dry (eq (romacs-agent-mail-rows--out output "dry_run") t))
        (n (or (romacs-agent-mail-rows--out output "messages_changed")
               (romacs-agent-mail-rows--out output "matching_threads") 0)))
    (romacs-agent-rows-format-summary
     (if dry "preview tag" "tagged mail")
     (list :count n (if dry "thread" "message")))))

(defun romacs-agent-mail-rows--compose-row (verb input)
  "Format starting row for VERB (`draft' or `send') from INPUT."
  (romacs-agent-rows-format-summary
   (concat verb " mail")
   (or (romacs-agent-rows--get input "mode")
       (and (romacs-agent-rows--get input "draft") "draft")
       "compose")
   (cons (romacs-agent-rows--field input "to") 28)
   (cons (romacs-agent-rows--field input "subject") 32)))

(defun romacs-agent-mail-rows--draft-row (input)
  "Format starting row for `mail_draft' INPUT."
  (let ((act (romacs-agent-rows--field input "action")))
    (if (and act (not (equal act "create")))
        (romacs-agent-rows-format-summary (concat "draft " act) (romacs-agent-rows--field input "draft"))
      (romacs-agent-mail-rows--compose-row "draft" input))))

(defun romacs-agent-mail-rows--draft-ended (input output)
  "Format ended row for `mail_draft' INPUT and OUTPUT."
  (let ((act (or (romacs-agent-rows--get input "action") "create")))
    (if (equal act "list")
        (romacs-agent-rows-format-spec '("drafts" (:count-out "drafts" "draft")) input output)
      (romacs-agent-rows-format-spec
       (list (pcase act ("discard" "discarded draft") ("update" "updated draft") (_ "drafted mail"))
             '(:out "draft"))
       input output))))

(defun romacs-agent-mail-rows--send-ended (input output)
  "Format ended row for `mail_send' INPUT and OUTPUT."
  (let ((status (or (romacs-agent-mail-rows--out output "status") "sent"))
        (to (or (romacs-agent-mail-rows--out output "to") (romacs-agent-rows--get input "to")))
        (subj (or (romacs-agent-mail-rows--out output "subject") (romacs-agent-rows--get input "subject"))))
    (romacs-agent-rows-format-summary
     (if (equal status "dry_run") "dry-run send" "sent mail")
     (cons (and (stringp to) to) 28)
     (cons (and (stringp subj) subj) 36))))

(defun romacs-agent-mail-rows--status-ended (_input output)
  "Format ended row for `mail_status' OUTPUT."
  (let* ((idx (romacs-agent-mail-rows--out output "index"))
         (threads (romacs-agent-rows--get idx "threads")))
    (romacs-agent-rows-format-summary "mail status" (and (integerp threads) (list :count threads "thread")))))

(defun romacs-agent-mail-rows--attachment-ended (_input output)
  "Format ended row for `mail_attachment' OUTPUT."
  (let ((p (romacs-agent-mail-rows--out output "path")))
    (romacs-agent-rows-format-summary "extracted attachment" (and (stringp p) (file-name-nondirectory p)))))

(defun romacs-agent-mail-rows--define ()
  "Register text-only chat row renderers for all `mail_*' MCP tools."
  (romacs-agent-rows-define "mail_status" :row (lambda (_in) "check mail status")
                            :ended #'romacs-agent-mail-rows--status-ended)
  (romacs-agent-rows-define "mail_search" :row #'romacs-agent-mail-rows--search-row
                            :ended #'romacs-agent-mail-rows--search-ended)
  (romacs-agent-rows-define "mail_read" :row #'romacs-agent-mail-rows--read-row
                            :ended #'romacs-agent-mail-rows--read-ended)
  (romacs-agent-rows-define "mail_attachment"
                            :row (lambda (in) (romacs-agent-rows-format-spec '("extract attachment" (:in "name")) in))
                            :ended #'romacs-agent-mail-rows--attachment-ended)
  (romacs-agent-rows-define "mail_contacts"
                            :row (lambda (in) (romacs-agent-rows-format-spec '("find contacts" (:in "query")) in))
                            :ended (lambda (in out) (romacs-agent-rows-format-spec '("contacts" (:count-out "contacts" "contact")) in out)))
  (romacs-agent-rows-define "mail_tag" :row #'romacs-agent-mail-rows--tag-row
                            :ended #'romacs-agent-mail-rows--tag-ended)
  (romacs-agent-mail-rows--define-draft-send))

(defun romacs-agent-mail-rows--define-draft-send ()
  "Register row renderers for `mail_draft', `mail_send', and `mail_sync'."
  (romacs-agent-rows-define "mail_draft"
                            :row #'romacs-agent-mail-rows--draft-row
                            :ended #'romacs-agent-mail-rows--draft-ended)
  (romacs-agent-rows-define "mail_send"
                            :row (lambda (in) (romacs-agent-mail-rows--compose-row "send" in))
                            :ended #'romacs-agent-mail-rows--send-ended)
  (romacs-agent-rows-define "mail_sync"
                            :row (lambda (in) (romacs-agent-rows-format-spec '("sync mail" (:in "account")) in))
                            :ended (lambda (in out)
                                     (cond ((eq (romacs-agent-rows--get in "dry_run") t) "mail sync dry-run")
                                           ((equal (romacs-agent-mail-rows--out out "status") "noop") "mail sync noop")
                                           (t "started mail sync")))))

(romacs-agent-mail-rows--define)

(provide 'romacs-agent-mail-rows)

;;;###autoload (with-eval-after-load 'romacs-agent-rows (require 'romacs-agent-mail-rows))

;;; romacs-agent-mail-rows.el ends here
