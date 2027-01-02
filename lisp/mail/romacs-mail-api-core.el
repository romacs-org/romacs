;;; romacs-mail-api-core.el --- Pure paging and sizing for headless mail API -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Purity: core

;;; Commentary:
;; Pure selection, paging, body-budget, and argument helpers for the headless
;; `romacs-mail-api-*' engine.  `romacs-mail-api-read' and
;; `romacs-mail-api-ops' ask the daemon, decode, and answer.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defun romacs-mail-api-core-arg (arguments name)
  "Return ARGUMENTS field NAME, mapping JSON `:null' to nil."
  (let ((value (gethash name arguments)))
    (unless (eq value :null) value)))

(defun romacs-mail-api-core-unread-p (row)
  "Return non-nil when message or tree ROW carries the `unread' tag."
  (let ((tags (gethash "tags" row)))
    (and (vectorp tags) (seq-contains-p tags "unread" #'equal))))

(defun romacs-mail-api-core-next-offset (offset shown total)
  "Where the page after SHOWN rows from OFFSET starts, or `:null' at TOTAL."
  (if (< (+ offset shown) total) (+ offset shown) :null))

(defun romacs-mail-api-core-page (rows named unread-only offset limit)
  "Return (PAGE TOTAL NEXT) of ROWS: LIMIT of those kept, from OFFSET.
Kept are rows whose mail the table NAMED has, any if it is nil, and only
unread ones if UNREAD-ONLY.  TOTAL counts the kept, NEXT is where to go on."
  (let* ((kept (cl-loop for row in rows
                        when (and (or (null named) (gethash (gethash "mail" row) named))
                                  (or (not unread-only) (romacs-mail-api-core-unread-p row)))
                        collect row))
         (total (length kept))
         (page (take limit (nthcdr offset kept))))
    (list page total (romacs-mail-api-core-next-offset offset (length page) total))))

(defun romacs-mail-api-core-body-cap (max-body budget)
  "How many characters of a body to give: MAX-BODY, or what BUDGET has left."
  (min max-body budget))

(defun romacs-mail-api-core-normalize-mode (mode)
  "Normalize compose MODE string, turning `reply-all' into `reply_all'."
  (if (equal mode "reply-all") "reply_all" (or mode "compose")))

(defun romacs-mail-api-core-read-limit (mode limit)
  "How many rows one reply in MODE holds for a caller's LIMIT, nil for default.
A tree's rows are short, so it gives more of them than of whole messages."
  (pcase-let ((`(,default . ,cap) (if (equal mode "tree") '(50 . 200) '(20 . 100))))
    (max 1 (min cap (or limit default)))))

(provide 'romacs-mail-api-core)
;;; romacs-mail-api-core.el ends here
