;;; romacs-agent-sent.el --- What became of a message a session sent -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session's message to another (romacs_task_send, romacs_task_reply)
;; waits in the receiver's queue, reaches its harness, or leaves the queue
;; unsent.  Its sender reads which (romacs#408) from what the receiver
;; already keeps: its queue (queued), the messages its turns took
;; (`romacs-agent-received': delivered, in which turn), and the sender's
;; own messages and queue (replied, by a message answering it).  Only what
;; leaves a queue is recorded here, as it leaves: written (delivered, its
;; turn not yet journaled), superseded by a `replace', or dropped (a
;; cancel).  That record is this process's alone: a restart keeps what
;; the queue and the journal keep.  A session's summary carries what
;; became of the messages it was sent, as plain data
;; (`romacs-agent-sent-of'), and romacs_task_status reads a sender's
;; there (`romacs-agent-sent-messages').

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-agent-state)

(defun romacs-agent-sent--own-p (message caller)
  "Whether MESSAGE is CALLER's own (a session id, or nil for outside
Romacs): sent by it, no task's result or copy."
  (and (not (plist-get message :wake))
       (equal (plist-get (plist-get message :from) :session) caller)))

(defun romacs-agent-tools--sent-by-p (item caller)
  "Whether ITEM, waiting, is CALLER's own messages (a session id, or nil
for outside Romacs) and nothing else: no task's result, no other sender's."
  (let ((messages (romacs-agent-item-messages item)))
    (and messages (cl-every (lambda (message) (romacs-agent-sent--own-p message caller)) messages))))

(defun romacs-agent-tools--waiting-from (target caller)
  "CALLER's messages waiting for TARGET that a `replace' takes the place
of: not one being written already."
  ;; A copy: the queue's tail, shared, grows as the replacement is queued.
  (cl-remove-if-not (lambda (item) (and (romacs-agent-tools--sent-by-p item caller)
                                        (not (memq (romacs-agent-item-held item) '(sending written)))))
                    (copy-sequence (romacs-agent-queue target))))

;;; What left a queue

(defvar romacs-agent-sent--left (make-hash-table :test #'eq :weakness 'key)
  "A session to the messages that left its queue, newest first, each
\(STATE . MESSAGE): STATE `delivered' (written), `superseded' or `dropped'.
At most `romacs-agent--received-limit' of them.")

(defun romacs-agent-sent-record (session item state)
  "Record ITEM's messages from other sessions, out of SESSION's queue, as
STATE; a message recorded already keeps what it was recorded as.  A
task's result is recorded too: as it answers a message, it says so."
  (let ((left (gethash session romacs-agent-sent--left)))
    (dolist (message (romacs-agent-item-messages item))
      (unless (cl-find (plist-get message :id) left :key (lambda (entry) (plist-get (cdr entry) :id)) :test #'equal)
        (push (cons state message) left)))
    (puthash session (seq-take left romacs-agent--received-limit) romacs-agent-sent--left)
    ;; Its summary carries them: at once, whenever a deferred hook runs.
    (romacs-agent--summary-stale (romacs-agent-id session))))

(defun romacs-agent-sent--dequeued (session item)
  "ITEM left SESSION's queue: its messages delivered when it was written,
else dropped."
  (when (romacs-agent-item-messages item)
    (romacs-agent-sent-record session item (if (eq (romacs-agent-item-held item) 'written) 'delivered 'dropped))))

(add-hook 'romacs-agent-dequeued-functions #'romacs-agent-sent--dequeued)

;;; What the sender reads

(defun romacs-agent-sent--entry (message state)
  "MESSAGE, in STATE, as plain data: its id, sender, turn, the id it
answers, and whether it is a task's result."
  (list :id (plist-get message :id) :from (plist-get (plist-get message :from) :session)
        :state state :turn (plist-get message :turn)
        :in-reply-to (plist-get message :in-reply-to) :wake (and (plist-get message :wake) t)))

(defun romacs-agent-sent-of (session)
  "The messages SESSION was sent by other sessions and what became of
each, as its summary keeps them (`romacs-agent-summary'): those waiting
first, newest first, `queued', then those its turns took, `delivered',
then those that left its queue unsent, each once."
  (let ((seen (make-hash-table :test #'equal)) (entries nil))
    (cl-flet ((add (message state)
                (unless (gethash (plist-get message :id) seen)
                  (puthash (plist-get message :id) t seen)
                  (push (romacs-agent-sent--entry message state) entries))))
      (dolist (item (reverse (romacs-agent-queue session)))
        (dolist (message (romacs-agent-item-messages item)) (add message 'queued)))
      (dolist (message (romacs-agent-received session)) (add message 'delivered))
      (pcase-dolist (`(,state . ,message) (gethash session romacs-agent-sent--left))
        (add message state)))
    (nreverse entries)))

(defun romacs-agent-sent--replies (target mine)
  "Of MINE, a session's messages (`romacs-agent-sent-of'), those from
session TARGET answering one, waiting or taken: a hash table of the id
each answers to its own id."
  (let ((replies (make-hash-table :test #'equal)))
    (dolist (entry mine)
      (when (and (plist-get entry :in-reply-to) (equal (plist-get entry :from) target)
                 (memq (plist-get entry :state) '(queued delivered)))
        (puthash (plist-get entry :in-reply-to) (plist-get entry :id) replies)))
    replies))

(defun romacs-agent-sent-messages (target messages caller mine)
  "CALLER's messages to session TARGET, as romacs_task_status's
sentMessages, from MESSAGES, TARGET's, and MINE, CALLER's own
\(`romacs-agent-sent-of').  CALLER is a session id, or nil for outside
Romacs.  Each says its messageId, its state (queued, delivered,
superseded, dropped or replied), turn, the turn of TARGET's that took
it, when known, and replyId, the message that answered it."
  (let ((replies (romacs-agent-sent--replies target mine)))
    (vconcat
     (cl-loop for entry in messages
              for id = (plist-get entry :id)
              for reply = (gethash id replies)
              when (and (not (plist-get entry :wake)) (equal (plist-get entry :from) caller))
              collect (romacs-mcp--object "messageId" id
                                          "state" (if reply "replied" (symbol-name (plist-get entry :state)))
                                          "turn" (or (plist-get entry :turn) :null)
                                          "replyId" (or reply :null))))))

(provide 'romacs-agent-sent)
;;; romacs-agent-sent.el ends here
