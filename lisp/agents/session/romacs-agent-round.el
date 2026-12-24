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

(defun romacs-agent-round--time (value)
  "VALUE when it is a time, or nil: a manifest can hold anything."
  (and (numberp value) value))

(defun romacs-agent-round-restore (session manifest)
  "Give SESSION the times MANIFEST kept, and return it."
  (cl-flet ((kept (name) (romacs-agent-round--time (gethash name manifest))))
    (setf (romacs-agent-created session) (kept "created")
          (romacs-agent-ended-at session) (kept "endedAt")
          (romacs-agent-round-at session) (kept "roundAt")))
  session)

(defun romacs-agent-round-fields (session)
  "SESSION's times as its manifest's fields: (NAME VALUE ...)."
  (list "created" (or (romacs-agent-created session) :null)
        "endedAt" (or (romacs-agent-ended-at session) :null)
        "roundAt" (or (romacs-agent-round-at session) :null)))

(defun romacs-agent-round--ends-p (session event)
  "Whether EVENT, not applied to SESSION yet, ends a turn of it.
An exit or a stop does only while a turn is open: an idle harness that
goes ended nothing."
  (pcase (plist-get event :type)
    ((or 'done 'unstarted) t)
    ((or 'exit (and 'status (guard (member (plist-get event :text) '("stopped" "cancelled")))))
     (> (or (romacs-agent-input-seq session) 0) (romacs-agent-done-seq session)))))

(defun romacs-agent-round-note (session event)
  "Note when SESSION's turn ended, if EVENT, about to be applied, ends it.
Only a delegated session's is asked for.  Non-nil when it did."
  (when (and (plist-get (romacs-agent-options session) :parent) (romacs-agent-round--ends-p session event))
    (setf (romacs-agent-ended-at session) (or (plist-get event :time) (float-time)))))

(defun romacs-agent-round-begin (session item)
  "Begin SESSION's round if ITEM does, written to it now by its user or its
parent.  Non-nil when it did."
  (when (and (eq (romacs-agent-item-held item) 'written)
             (or (romacs-agent-item-user item)
                 (seq-some (lambda (message) (equal (plist-get message :kind) "parent"))
                           (romacs-agent-item-messages item))))
    (setf (romacs-agent-round-at session) (float-time))))

(provide 'romacs-agent-round)
;;; romacs-agent-round.el ends here
