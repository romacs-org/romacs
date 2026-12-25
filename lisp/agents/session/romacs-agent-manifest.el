;;; romacs-agent-manifest.el --- When a session's manifest is written  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a session learns is written to its manifest at once, but not while it
;; replays: then once, when its replay ends.  romacs-agent-journal.el writes.

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-agent-journal)
(require 'romacs-agent-relay)
(require 'romacs-agent-round)

(defun romacs-agent--keep-harness-session (session)
  "Write SESSION's harness conversation and segments to its manifest; a
failed write is said, not signalled.  Non-nil unless it failed."
  (condition-case err
      (progn (when-let* ((native (romacs-agent-harness-session session)))
               (romacs-agent--put-harness-session session native))
             t)
    (file-error (message "Could not keep the harness session for %s: %s"
                         (romacs-agent-id session) (error-message-string err))
                nil)))

(defvar romacs-agent--manifest-owed (make-hash-table :test #'eq :weakness 'key)
  "The sessions whose replay put off a manifest write
\(`romacs-agent--manifest-later').")

(defun romacs-agent--manifest-later (session)
  "Whether SESSION replays (`romacs-agent--replaying-p'): its manifest is
then written once, as it is when its replay ends
\(`romacs-agent--manifest-caught-up'), not a record at a time."
  (when (romacs-agent--replaying-p session)
    (puthash session t romacs-agent--manifest-owed)))

(defun romacs-agent--manifest-caught-up (session)
  "Write what SESSION's replay put off of its manifest, its harness
conversation, segments and title as the replay left them; each field
only when it changed (`romacs-agent--manifest-put').  A failed write is
said, and owed still: written at its next catching up."
  (when (gethash session romacs-agent--manifest-owed)
    (let* ((connection (romacs-agent-connection session))
           (kept (romacs-agent--keep-harness-session session))
           (titled (and (romacs-agent--same-attachment-p session connection)
                        (condition-case err (progn (romacs-agent--update-manifest session) t)
                          (file-error (message "Could not update the manifest for %s: %s"
                                               (romacs-agent-id session) (error-message-string err))
                                      nil)))))
      (when (and kept titled (romacs-agent--same-attachment-p session connection))
        (remhash session romacs-agent--manifest-owed)))))

(add-hook 'romacs-agent-caught-up-functions #'romacs-agent--manifest-caught-up)
(add-hook 'romacs-agent-replay-aborted-functions #'romacs-agent--manifest-caught-up)

(defun romacs-agent--manifest-soon (session)
  "Write SESSION's title and times to its manifest, once its replay is over."
  (unless (romacs-agent--manifest-later session) (romacs-agent--update-manifest session)))

(defun romacs-agent--keep-round (session)
  "Write SESSION's changed times; a failed write is said and stops no turn."
  (with-demoted-errors "Could not keep an agent's times: %S" (romacs-agent--manifest-soon session)))

(defun romacs-agent--round-written (session item)
  "Keep when SESSION's round began if ITEM, taken out of its queue, began it."
  (when (and (eq (romacs-agent-item-held item) 'written) (romacs-agent-round-begins-p item))
    (romacs-agent--keep-round session)))

(add-hook 'romacs-agent-dequeued-functions #'romacs-agent--round-written)

(defun romacs-agent--undo-round (session round)
  "Give SESSION the round it had before a message that never arrived.
ROUND is (BEFORE . BEGAN): when that one began, and the message's own, or
nil.  A round begun since stays."
  (when (and (cdr round) (eql (cdr round) (romacs-agent-round-at session)))
    (setf (romacs-agent-round-at session) (car round))
    (romacs-agent--keep-round session)))

(provide 'romacs-agent-manifest)
;;; romacs-agent-manifest.el ends here
