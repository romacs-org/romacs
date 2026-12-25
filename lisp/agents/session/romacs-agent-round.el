;;; romacs-agent-round.el --- When a round began and its threads ended  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat's round is what goes on since its user last wrote to it: the
;; threads it delegated that have not ended, and those that ended since.
;; Three times tell it.  Each is a field of the session and of its manifest,
;; so a restored chat and a thread not loaded say the same:
;;
;;   `romacs-agent-created'   when the session was made
;;   `romacs-agent-ended-at'  when its last turn ended, done, failed or cut
;;   `romacs-agent-round-at'  when its round began
;;
;; A delegated session's parent stands in its user's place.  Results, wakes
;; and messages from other sessions begin no round.

;;; Code:

(require 'seq)
(require 'romacs-agent-core)
(require 'romacs-agent-record)

(defun romacs-agent-round-restore (session manifest)
  "Give SESSION the times MANIFEST kept, and return it."
  (cl-flet ((kept (name) (romacs-agent--time (gethash name manifest))))
    (setf (romacs-agent-created session) (kept "created")
          (romacs-agent-ended-at session) (kept "endedAt")
          (romacs-agent-round-at session) (kept "roundAt")))
  session)

(defun romacs-agent-round-fields (session)
  "SESSION's times as its manifest's fields: (NAME VALUE ...)."
  (list "created" (or (romacs-agent-created session) :null)
        "endedAt" (or (romacs-agent-ended-at session) :null)
        "roundAt" (or (romacs-agent-round-at session) :null)))

(defun romacs-agent-round-note (session event replayed)
  "Note when SESSION's turn ended: when EVENT, which ends it, was heard.
Only a delegated session's is asked for.  A REPLAYED one moves none noted
later, and says when or is left out.  Non-nil when noted."
  (when (plist-get (romacs-agent-options session) :parent)
    (let ((time (plist-get event :time)))
      (when-let* ((at (if replayed
                          (and time (max time (or (romacs-agent-ended-at session) time)))
                        (or time (float-time)))))
        (setf (romacs-agent-ended-at session) at)))))

(defun romacs-agent-round-begins-p (item)
  "Whether ITEM begins a round when written: its user or its parent wrote it."
  (or (romacs-agent-item-user item)
      (seq-some (lambda (message) (equal (plist-get message :kind) "parent"))
                (romacs-agent-item-messages item))))

(defun romacs-agent-round-begin (session items)
  "Begin SESSION's round, ITEMS written to it now, if one of them does.
When it began, or nil."
  (when (seq-some #'romacs-agent-round-begins-p items)
    (setf (romacs-agent-round-at session) (float-time))))

(provide 'romacs-agent-round)
;;; romacs-agent-round.el ends here
