;;; romacs-agent-mail-core.el --- Which mail an agent's answer holds -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Purity: core

;;; Commentary:
;; The part of what was found that one answer of the mail tools holds: which
;; messages are kept, the page of them, where the next one starts, and how
;; much of a body fits.  `romacs-agent-mail-read' and `romacs-agent-mail-ops'
;; ask the daemon, decode and answer.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defun romacs-agent-mail-core-unread-p (row)
  "Return non-nil when message or tree ROW carries the `unread' tag."
  (let ((tags (gethash "tags" row)))
    (and (vectorp tags) (seq-contains-p tags "unread" #'equal))))

(defun romacs-agent-mail-core-next-offset (offset shown total)
  "Where the page after SHOWN rows from OFFSET starts, or `:null' at TOTAL."
  (if (< (+ offset shown) total) (+ offset shown) :null))

(defun romacs-agent-mail-core-page (rows named unread-only offset limit)
  "Return (PAGE TOTAL NEXT) of ROWS: LIMIT of those kept, from OFFSET.
Kept are rows whose mail the table NAMED has, any if it is nil, and only
unread ones if UNREAD-ONLY.  TOTAL counts the kept, NEXT is where to go on."
  (let* ((kept (cl-loop for row in rows
                        when (and (or (null named) (gethash (gethash "mail" row) named))
                                  (or (not unread-only) (romacs-agent-mail-core-unread-p row)))
                        collect row))
         (total (length kept))
         (page (take limit (nthcdr offset kept))))
    (list page total (romacs-agent-mail-core-next-offset offset (length page) total))))

(defun romacs-agent-mail-core-body-cap (max-body budget)
  "How many characters of a body to give: MAX-BODY, or what BUDGET has left."
  (min max-body budget))

(provide 'romacs-agent-mail-core)
;;; romacs-agent-mail-core.el ends here
