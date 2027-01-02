;;; romacs-agent-messages.el --- Observe explicit correspondence  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Delivery never waits for this log.  Hold an observation across the
;; send because a dequeue can precede its return.  Only the worker touches
;; SQLite.  A query takes its turn after earlier writes, including pending
;; ones, and reports any loss observed in this process.

;;; Code:

(require 'cl-lib)
(require 'isolate)
(require 'romacs-mcp)
(require 'romacs-agent-state)

(cl-defstruct (romacs-agent-messages--log (:conc-name romacs-agent-messages--))
  directory pending (bytes 0) timer busy gap)

(defvar romacs-agent-messages--store nil)
(defvar romacs-agent-messages--sending (make-hash-table :test #'equal))

(defvar romacs-agent-messages--worker nil)
(defvar romacs-agent-messages--expiry nil)
(defvar romacs-agent-messages--waiters nil
  "Queued query requests `(LOG QUERY CALLBACK)' waiting on a busy flush.")

(defun romacs-agent-messages--acquire ()
  "Reuse the correspondence worker so bursts need only one launch."
  (when (timerp romacs-agent-messages--expiry)
    (cancel-timer romacs-agent-messages--expiry))
  (unless (and romacs-agent-messages--worker (isolate-live-p romacs-agent-messages--worker))
    (setq romacs-agent-messages--worker
          (isolate-create :name "Agent messages" :require '(romacs-agent-messages-store))))
  romacs-agent-messages--worker)

(defun romacs-agent-messages--current ()
  "The log for this agent state root, without touching disk."
  (let ((dir (expand-file-name "correspondence" (romacs-agent--state-root))))
    (unless (and romacs-agent-messages--store
                 (equal dir (romacs-agent-messages--directory romacs-agent-messages--store)))
      (setq romacs-agent-messages--store (make-romacs-agent-messages--log :directory dir)))
    romacs-agent-messages--store))

(defun romacs-agent-messages--schedule (log)
  "Arrange a flush of LOG only when there is work and no running job."
  (when (and (romacs-agent-messages--pending log)
             (not (or (romacs-agent-messages--timer log) (romacs-agent-messages--busy log))))
    (setf (romacs-agent-messages--timer log)
          (run-at-time 0.1 nil #'romacs-agent-messages--flush log))))

(defun romacs-agent-messages--finish (log callback rows failure)
  "Release LOG, give ROWS or FAILURE to CALLBACK and drain new arrivals."
  (setf (romacs-agent-messages--busy log) nil)
  (when failure (setf (romacs-agent-messages--gap log) failure))
  (unwind-protect
      (when callback (funcall callback rows failure))
    (when romacs-agent-messages--worker
      (setq romacs-agent-messages--expiry
            (run-at-time 60 nil #'isolate-retire romacs-agent-messages--worker)))
    (if-let* ((waiter (assq log romacs-agent-messages--waiters)))
        (progn
          (setq romacs-agent-messages--waiters (delq waiter romacs-agent-messages--waiters))
          (romacs-agent-messages--flush log (nth 1 waiter) (nth 2 waiter)))
      (romacs-agent-messages--schedule log))))

(defun romacs-agent-messages--submit (log query callback)
  "Flush LOG with QUERY for CALLBACK, or queue a waiter while LOG is busy."
  (if (romacs-agent-messages--busy log)
      (let ((waiter (list log query callback)))
        (setq romacs-agent-messages--waiters (nconc romacs-agent-messages--waiters (list waiter)))
        waiter)
    (romacs-agent-messages--flush log query callback)
    nil))

(defun romacs-agent-messages--flush (log &optional query callback)
  "Send LOG's pending entries and optional QUERY to one worker for CALLBACK."
  (when-let* ((timer (romacs-agent-messages--timer log)))
    (cancel-timer timer)
    (setf (romacs-agent-messages--timer log) nil))
  (let ((batch (nreverse (romacs-agent-messages--pending log)))
        (isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot)))
    (setf (romacs-agent-messages--pending log) nil
          (romacs-agent-messages--bytes log) 0
          (romacs-agent-messages--busy log) t)
    (condition-case err
        (isolate-on-done
         (isolate-spawn 'romacs-agent-messages-store-run
                        (romacs-agent-messages--directory log) batch query
                        :isolate (romacs-agent-messages--acquire))
         (lambda (done)
           (let (rows failure)
             (condition-case reason
                 (setq rows (thaw (isolate-await done)))
               ((error quit) (setq failure (error-message-string reason))))
             (romacs-agent-messages--finish log callback rows failure))))
      ((error quit) (romacs-agent-messages--finish log callback nil (error-message-string err))))))

(defun romacs-agent-messages--append (entry)
  "Buffer one admission or outcome ENTRY without delaying the sender."
  (let* ((log (romacs-agent-messages--current))
         (size (if (= (length entry) 2) 0 (string-bytes (aref entry 7)))))
    (if (or (>= (length (romacs-agent-messages--pending log)) 128)
            (> (+ size (romacs-agent-messages--bytes log)) 1048576))
        (setf (romacs-agent-messages--gap log) "Message log buffer full")
      (push entry (romacs-agent-messages--pending log))
      (cl-incf (romacs-agent-messages--bytes log) size)
      (romacs-agent-messages--schedule log))))

(defun romacs-agent-messages-outcome (message state)
  "Notice MESSAGE leaving the queue in STATE, possibly during its send."
  (when (and (not (plist-get message :wake)) (plist-get (plist-get message :from) :session))
    (let* ((id (plist-get message :id))
           (entry (gethash id romacs-agent-messages--sending)))
      (if entry
          (unless (aref entry 8) (aset entry 8 (symbol-name state)))
        (romacs-agent-messages--append (vector (symbol-name state) id))))))

(defun romacs-agent-messages--admitted (target entry delivery)
  "Resolve provisional ENTRY from DELIVERY or evidence left in TARGET."
  (let ((id (aref entry 0)))
    (remhash id romacs-agent-messages--sending)
    (when (or (memq delivery '(sent steered queued interrupting))
              (equal (aref entry 8) "delivered")
              (and (null delivery)
                   (cl-some (lambda (item)
                              (cl-find id (romacs-agent-item-messages item)
                                       :key (lambda (m) (plist-get m :id)) :test #'equal))
                            (romacs-agent-queue target))))
      (unless (aref entry 8)
        (aset entry 8 (if (memq delivery '(sent steered)) "delivered" "queued")))
      (romacs-agent-messages--append entry))))

(defun romacs-agent-messages-observe (target message text send)
  "Call SEND unchanged, observing admission of MESSAGE with TEXT to TARGET."
  (let* ((from (plist-get message :from))
         (sender (plist-get from :session))
         (id (plist-get message :id)))
    (if (or (not sender) (plist-get message :wake))
        (funcall send)
      (let ((entry (vector id (plist-get message :sent) sender (romacs-agent-id target)
                           (plist-get message :kind) (if (plist-get from :by-user) 1 0)
                           (plist-get message :in-reply-to) text nil))
            delivery)
        (puthash id entry romacs-agent-messages--sending)
        (unwind-protect (setq delivery (funcall send))
          (ignore-errors (romacs-agent-messages--admitted target entry delivery)))))))

(defun romacs-agent-messages--query (args)
  "Validate ARGS and return the worker's bounded page request."
  (let* ((id (gethash "messageId" args))
         (kind (gethash "kind" args (if id "all" "external")))
         (limit (gethash "limit" args 10))
         (offset (gethash "textOffset" args 0)))
    (unless (member kind '("all" "external" "parent" "child" "sibling"))
      (user-error "Unknown message kind"))
    (unless (<= 1 limit 10) (user-error "limit must be 1 to 10"))
    (when (or (< offset 0) (and (> offset 0) (not id)))
      (user-error "Use a nonnegative textOffset with messageId"))
    (list (unless (equal kind "all") kind) (gethash "session" args)
          (gethash "since" args 0) (gethash "contains" args)
          (gethash "cursor" args) id offset limit)))

(defun romacs-agent-messages--row (row offset)
  "Present ROW's text from OFFSET with a continuation when clipped."
  (pcase-let ((`(,id ,sent ,from ,to ,kind ,user ,reply ,state ,text ,size) row))
    (let ((next (+ offset (length text))))
      (romacs-mcp--object
       "messageId" id "sentAt" sent "from" from "to" to "kind" kind
       "fromLink" (concat "agent:" from) "toLink" (concat "agent:" to)
       "byUser" (if (zerop user) :false t) "inReplyTo" (or reply :null)
       "lastObserved" state "text" text "nextTextOffset" (if (< next size) next :null)))))

(defun romacs-agent-messages--page (log rows query)
  "Present ROWS from LOG with QUERY's continuation and any known gaps."
  (let* ((limit (nth 7 query))
         (page (seq-take rows limit))
         (gap (romacs-agent-messages--gap log)))
    (romacs-mcp--object
     "messages" (vconcat (mapcar (lambda (row) (romacs-agent-messages--row row (nth 6 query))) page))
     "nextCursor" (if (> (length rows) limit) (caar (last page)) :null)
     "incomplete" (if gap t :false) "gap" (or gap :null))))

(defun romacs-agent-messages (arguments)
  "Return a deferred page of explicit correspondence matching ARGUMENTS.
See the tool romacs_task_messages for filters.  Never load a session."
  (let ((query (romacs-agent-messages--query arguments))
        (log (romacs-agent-messages--current))
        waiter)
    (romacs-mcp-defer-callback
     nil
     (lambda (resolve reject)
       (setq waiter (romacs-agent-messages--submit
                     log query
                     (lambda (rows _error)
                       (condition-case err
                           (funcall resolve (romacs-agent-messages--page log rows query))
                         (error (funcall reject err)))))))
     (lambda ()
       (when waiter
         (setq romacs-agent-messages--waiters (delq waiter romacs-agent-messages--waiters)))))))

(provide 'romacs-agent-messages)
;;; romacs-agent-messages.el ends here
