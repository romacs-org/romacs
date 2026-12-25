;;; romacs-agent-queue.el --- Queued messages -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Admit, coalesce and dispatch queue items.  Keep the queue in sync
;; with its durable backing when the user holds, edits or reorders it.
;; Submission of a user's draft starts in romacs-agent-submit.el.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-agent-launch)
(require 'romacs-mcp)
(require 'romacs-agent-delivery)
(require 'romacs-agent-store)
(require 'romacs-agent-journal-file)

;;; Queue items, admission and dispatch

;; A message for a harness is an item of its queue, written by one
;; dispatcher when one predicate says it may be (romacs#308): whether a
;; message may go is never decided where it is sent.

(defvar romacs-agent--queue-quiet nil
  "Non-nil while a queue is rebuilt whole: its views are told once, after.")

(defun romacs-agent--renewal-item (session)
  "The fallback message of SESSION's automatic renewal, when it may go."
  (when-let* ((prompt (romacs-agent--pending-renewal-input session))
              (item (romacs-agent-item
                     prompt :kind 'next :own romacs-agent--renew-continuation
                     :valid (lambda ()
                              (and (not (romacs-agent-queue session))
                                   (equal prompt (romacs-agent--pending-renewal-input session))))))
              ((romacs-agent--may-write-p session item)))
    item))

(defun romacs-agent--next-item (session)
  "The first message SESSION may send now, or nil.
One that goes now (`romacs-agent--goes-p') may pass one that waits: a
steer passes a message waiting for a new turn.  A hold's own prompt
waits first.  An automatic renewal supplies a message
to an empty queue."
  (if-let* ((head (car (romacs-agent-queue session))))
      ;; Its gate asked first: a hold predicate may wait, and what waits
      ;; may change meanwhile, so the head is read again after.
      (when (and (romacs-agent--open-p session (romacs-agent-item-token head))
                 (eq head (car (romacs-agent-queue session))))
        (cond ((romacs-agent-item-held head) nil)
              ((romacs-agent--goes-p session head) head)
              ;; The first that goes passes what waits, never what its
              ;; user holds: that and what waits behind it wait.
              (t (cl-loop for item in (cdr (romacs-agent-queue session))
                          until (romacs-agent-item-held item)
                          when (romacs-agent--goes-p session item)
                          return item))))
    ;; Its directory gone, the run that follows takes it (`romacs-agent--stranded-p').
    (unless (romacs-agent--cwd-gone-p session) (romacs-agent--renewal-item session))))

(defun romacs-agent--check-item-input (session item)
  "Check ITEM's /compact command against SESSION's current harness and brief."
  (romacs-agent--compact-input session (romacs-agent-item-text item) (romacs-agent-item-images item)
                               (romacs-agent-item-own item) (romacs-agent-item-messages item)))

(defun romacs-agent--wanted-item-p (session item)
  "Whether ITEM is still wanted at dispatch time.
Renewing or switching harnesses can invalidate a queued /compact.
Report validation errors on SESSION and let the next message go."
  (let ((valid (romacs-agent-item-valid item)))
    (condition-case err
        (when (or (null valid) (funcall valid))
          (romacs-agent--check-item-input session item)
          t)
      (error (romacs-agent--raise session (list :type 'error :text (format "A message was not sent: %s"
                                                                          (error-message-string err))))
             nil))))

(defun romacs-agent--validate-queue-group (session head)
  "Group HEAD and validate its followers as (PARTS . STALE) in SESSION.
Start at HEAD so results passing a queued draft stay together."
  (let ((queue (memq head (romacs-agent-queue session))) (parts (list head)) (stale nil))
    (when (and queue (romacs-agent--joinable-p session head))
      (let ((results (romacs-agent--results-p head)))
        ;; A validator can reorder items farther down the queue.
        (cl-loop for item in (cdr queue)
                 while (romacs-agent--queue-group-follower-p session item results)
                 do (if (romacs-agent--wanted-item-p session item) (push item parts) (push item stale)))))
    (cons (nreverse parts) stale)))

(defvar romacs-agent--admitting-item nil
  "The item whose synchronous sender must receive its own write error.")

(defun romacs-agent--write-queue-group (session parts)
  "Write PARTS as one turn, restoring any uncommitted items on failure.
A journal records their IDs.  A memory-only ring cannot, so persist
the in-flight state before handing it the line.  Per-turn commands
take their single row off the queue before launching."
  (let ((early (romacs-agent--per-turn-p session))
        (connection (romacs-agent-connection session))
        (marked nil))
    (unwind-protect
        (progn
          (when early (romacs-agent--unkeep-items session parts))
          (dolist (part parts)
            (unless (or early (romacs-agent-item-id part))
              (setf (romacs-agent-item-id part) (romacs-agent--uuid)))
            (setf (romacs-agent-item-held part) 'sending))
          (when (and (processp connection) (process-get connection 'ring-host))
            (condition-case err
                (apply #'romacs-agent-store-queued-update (romacs-agent-id session) parts)
              ;; Cancellation can clear the file while the store is looked up.
              (user-error (if (romacs-agent-cancelled session) (throw 'defer-input nil)
                            (signal (car err) (cdr err))))))
          (setq marked t)
          (let ((romacs-agent--writing (cons session parts)))
            (romacs-agent--write session (romacs-agent--joined parts) (delq nil (mapcar #'romacs-agent-item-id (cdr parts))))
            ;; A driver can finish without going through `romacs-agent--sent'.
            (unless (eq (romacs-agent-item-held (car parts)) 'written) (romacs-agent--written nil))))
      (unless (eq (romacs-agent-item-held (car parts)) 'written)
        (setf (gethash session romacs-agent--unconfirmed)
              (assq-delete-all parts (gethash session romacs-agent--unconfirmed)))
        (dolist (part parts) (setf (romacs-agent-item-held part) nil))
        ;; With no mark made here, a first save can have kept one meanwhile.
        (when marked (romacs-agent--save-delivery session parts))
        (when early (romacs-agent--keep-item session (car parts)))))))

(defvar romacs-agent--delivering (make-hash-table :test #'eq)
  "Groups still reserved by their session while delivery callbacks run.")

(defun romacs-agent--notify-delivered (session parts)
  "Run delivery callbacks for SESSION's PARTS and propagate the first failure."
  (puthash parts session romacs-agent--delivering)
  (unwind-protect
      (let ((failed nil))
        (dolist (part parts)
          (when-let* ((delivered (romacs-agent-item-delivered part)))
            (condition-case err (funcall delivered)
              ((error quit) (setq failed (or failed err))))))
        (when failed (signal (car failed) (cdr failed))))
    (remhash parts romacs-agent--delivering)))

(defun romacs-agent--queued-id-set (ids)
  "Index queued message IDS for lookup by value, or return nil for none."
  (when ids
    (let ((known (make-hash-table :test #'equal)))
      (dolist (id ids known) (puthash id t known)))))

(defun romacs-agent--queued-except (items ids)
  "Keep ITEMS in order except for those named by IDS."
  (if-let* ((known (and items (romacs-agent--queued-id-set ids))))
      (cl-loop for item in items unless (gethash (romacs-agent-item-id item) known) collect item)
    items))

(defun romacs-agent--outstanding-ids (session)
  "IDs awaiting their live group's echo in SESSION."
  (cl-loop for group in (gethash session romacs-agent--unconfirmed)
           append (mapcar #'romacs-agent-item-id (car group))))

(defun romacs-agent--inactive-rows (session saved)
  "Rows of SAVED neither queued nor awaiting an echo in SESSION."
  (romacs-agent--queued-except
   saved (append (mapcar #'romacs-agent-item-id (romacs-agent-queue session))
                 (romacs-agent--outstanding-ids session))))

(defun romacs-agent--replay-queue (session host)
  "Index SESSION's saved rows once for HOST's replay, excluding active writes."
  (or (process-get host 'replay-queue)
      (let ((rows (make-hash-table :test #'equal)) (id (romacs-agent-id session)))
        (when (file-exists-p (romacs-agent-store--queued-file id))
          (dolist (item (romacs-agent--queued-except (romacs-agent-store-queued id) (romacs-agent--outstanding-ids session)))
            (puthash (romacs-agent-item-id item) item rows)))
        (process-put host 'replay-queue rows)
        rows)))

(defun romacs-agent--confirm-input (session input)
  "Retire only an exact echo of SESSION's group in INPUT."
  (when-let* ((id (gethash "romacsQueued" input))
              ((not (or (romacs-agent-caught-up session) (romacs-agent--replay-copy-p session))))
              (host (romacs-agent-connection session)) ((processp host))
              (rows (romacs-agent--replay-queue session host))
              (confirmed (cl-loop for key in (cons id (append (gethash "romacsJoined" input) nil))
                                  for item = (gethash key rows) when item collect item)))
    (dolist (item confirmed)
      ;; Restore can run between two replay records, creating new objects.
      (let* ((key (romacs-agent-item-id item))
             (waiting (cl-find key (romacs-agent-queue session) :key #'romacs-agent-item-id :test #'equal)))
        (remhash key rows)
        (when (and waiting (not (memq (romacs-agent-item-held waiting) '(sending written))))
          (romacs-agent--dequeue session waiting t))))
    (romacs-agent--unkeep-items session confirmed))
  (when-let* ((id (gethash "romacsQueued" input))
              (groups (gethash session romacs-agent--unconfirmed))
              (group (cl-find id groups :test #'equal :key (lambda (g) (romacs-agent-item-id (caar g)))))
              (parts (car group))
              ((equal (append (gethash "romacsJoined" input) nil) (mapcar #'romacs-agent-item-id (cdr parts)))))
    (setf (nth 2 group) 'echoed
          (gethash session romacs-agent--unconfirmed) (delq group groups))
    (dolist (item parts) (romacs-agent--draft-written (romacs-agent-item-id item)))
    ;; A fast echo leaves retirement to the dispatcher.
    (unless (memq (car parts) (romacs-agent-queue session))
      (romacs-agent--after-write
       "Confirming a message"
       (lambda ()
         (romacs-agent--unkeep-items session parts)
         (romacs-agent--observe (lambda () (romacs-agent--notify-delivered session parts))))))))

(defun romacs-agent--missing-write-p (session host group)
  "Whether SESSION's HOST proves it never stored GROUP.
A ring may prune an input but never lowers its request counter."
  (pcase-let* ((`(,parts ,previous ,request . ,_) group)
               (run (process-get previous 'host-run)))
    (and host request run (equal run (process-get host 'host-run))
         (if (process-get host 'ring-host)
             (when-let* ((last (process-get host 'last-request)))
               (< last request))
           (and (file-regular-p (expand-file-name "journal.jsonl" (romacs-agent-dir session)))
                (equal '(t) (romacs-agent--journal-file-inputs session (mapcar #'romacs-agent-item-id parts))))))))

(defun romacs-agent--save-delivery (session items)
  "Persist SESSION's recovered or uncertain delivery marks for ITEMS."
  (romacs-agent--after-write
   "Saving queued delivery"
   (lambda () (romacs-agent-store-queued-delivery (romacs-agent-id session) items))))

(defun romacs-agent--undo-write (session group)
  "Undo the tentative effects of SESSION's missing GROUP."
  ;; Undo only this write's tentative opening, never a harness
  ;; turn that started or ended while the message was missing.
  (when (and (not (nth 4 group)) (eq (plist-get (romacs-agent-driver-state session) :turn-open) 'sent))
    (romacs-agent--apply-driver-state session '(:turn-open nil)))
  (when (and (nth 3 group) (not (romacs-agent-brief session)))
    (setf (romacs-agent-brief session) (nth 3 group)))
  ;; A round it began, none begun since.
  (pcase-let ((`(,before . ,began) (nth 5 group)))
    (when (and began (eql began (romacs-agent-round-at session)))
      (setf (romacs-agent-round-at session) before)
      (romacs-agent--keep-round session)))
  (dolist (item (car group))
    (setf (romacs-agent-item-held item) nil)
    (when-let* ((draft (gethash (romacs-agent-item-id item) romacs-agent--submit-drafts)))
      (setcar draft 'queued))))

(defun romacs-agent--recover-writes (session)
  "After replay, restore only SESSION's provably missing writes."
  (let* ((host (romacs-agent-connection session))
         (all (gethash session romacs-agent--unconfirmed))
         ;; A blocked writer still owns its group.  Only an echo may
         ;; retire it before the dispatcher takes its head off the queue.
         (waiting (lambda (g) (or (eq host (cadr g)) (memq (caar g) (romacs-agent-queue session)))))
         (groups (cl-remove-if waiting all))
         ;; Journal reads can wait.  Leave the groups visible until then.
         (missing (mapcar (lambda (g) (romacs-agent--missing-write-p session host g)) groups))
         retry unsure marks)
    (when (and groups (if host (romacs-agent--current-connection-p session host)
                        (eq (romacs-agent-state session) 'ended)))
      (setf (gethash session romacs-agent--unconfirmed)
            (cl-set-difference (gethash session romacs-agent--unconfirmed) groups :test #'eq))
      (dolist (group groups)
        (let ((parts (car group)))
          (when-let* ((grant (gethash session romacs-agent--contacts))
                      ((cl-find (car grant) parts :key #'romacs-agent-item-id :test #'equal)))
            (remhash session romacs-agent--contacts))
          (if (and (pop missing) (not (romacs-agent-cancelled session)))
              (progn
                (romacs-agent--undo-write session group)
                (setq marks (append parts marks) retry (append parts retry)))
            (dolist (item parts) (romacs-agent--draft-unsure (romacs-agent-item-id item)))
            (setq unsure (append parts unsure)))))
      ;; Publish the entire queue before a store wait or a change hook.
      (when retry
        (let ((romacs-agent--queue-quiet t))
          (romacs-agent--rebuild-queue session (romacs-agent--restored-order (romacs-agent-queue session) retry))))
      (romacs-agent--save-delivery session (append marks unsure))
      (when retry (romacs-agent--changed session))
      (when unsure
        (romacs-agent--raise session (list :type 'error :unsure t
                                           :text (concat "Delivery unconfirmed. Use romacs-agent-resolve-queued to review: "
                                                         (mapconcat #'romacs-agent-item-text unsure "\n"))))))))

(setq romacs-agent--input-echo-function #'romacs-agent--confirm-input
      romacs-agent--recover-writes-function #'romacs-agent--recover-writes)

(defun romacs-agent--finish-pending (session)
  "Reconcile a write that outlived SESSION's attachment."
  (let ((host (romacs-agent-connection session)))
    (cond ((romacs-agent--control-ready-p session host)
           (romacs-agent--recover-writes session)
           ;; A quit unwinds the dispatch loop, including its retry.
           (romacs-agent--dispatch-soon session))
          ((not host)
           (if (eq (romacs-agent-state session) 'ended)
               (romacs-agent--recover-writes session)
             (romacs-agent--raise session '(:type error :unsure t
                                            :text "Connection lost during send. Delivery unconfirmed until reconnect.")))))))

(defun romacs-agent--send-queue-group (session next)
  "Write NEXT with its group and dequeue it once written.
On a persistent connection keep the rows and callbacks until echoed."
  ;; A fast echo retires the row before its delivery callback can fail.
  (pcase-let ((queued (memq next (romacs-agent-queue session)))
              (`(,parts . ,stale) (romacs-agent--validate-queue-group session next))
              (romacs-agent--write-group nil) (pending nil))
    (condition-case err
        (progn
          ;; A kept row restored after the write is skipped by its journaled id.  Every accepted
          ;; entry goes off the queue before a view or a quit can run, the write quittable as its caller's.
          (let ((caller inhibit-quit) (inhibit-quit t))
            (unwind-protect (let ((inhibit-quit caller)) (romacs-agent--write-queue-group session parts))
              (when (eq (romacs-agent-item-held (car parts)) 'written)
                (let ((romacs-agent--queue-quiet t))
                  (when (and romacs-agent--write-group (null (nth 2 romacs-agent--write-group)))
                    (romacs-agent--save-delivery session parts))
                  ;; A follower's dequeue hook or the store may wait for an
                  ;; echo.  Check again while the head still owns the group.
                  (dolist (part (cdr parts)) (romacs-agent--dequeue session part t))
                  (setq pending (unless (romacs-agent--echoed-p) romacs-agent--write-group))
                  (unwind-protect (unless pending (romacs-agent--unkeep-items session parts))
                    (romacs-agent--dequeue session next t)
                    (dolist (item stale) (romacs-agent--dequeue session item))))
                (if pending
                    (unless (eq (cadr pending) (romacs-agent-connection session))
                      (romacs-agent--finish-pending session))
                  (romacs-agent--observe (lambda () (romacs-agent--notify-delivered session parts)))))))
          (romacs-agent--after-write "romacs-agent--changed" (lambda () (romacs-agent--changed session))))
      (error
       (if (and queued (not (memq romacs-agent--admitting-item parts)))
           (throw 'queued-write-failed err)
         (signal (car err) (cdr err)))))))

(defun romacs-agent--dispatch-one (session)
  "Send or discard the next eligible item.  Return non-nil on progress:
an item written, or taken out of the queue.  A renewal's prompt let go
is none: in no queue, it would be the next item again.
A queued item is captured `sending' as it is chosen, before anything can
wait (its validator), so nothing takes it out of the queue or changes it
meanwhile; unwritten, it is let go again."
  (let* ((romacs-agent--dispatch-connection (romacs-agent-connection session))
         (next (romacs-agent--next-item session)))
    (when next
      (when (memq next (romacs-agent-queue session))
        (setf (romacs-agent-item-held next) 'sending))
      (unwind-protect
          (cond ((not (romacs-agent--wanted-item-p session next)) (romacs-agent--dequeue session next))
                ((romacs-agent--encodable-p next)
                 (catch 'defer-input (romacs-agent--send-queue-group session next) t))
                (t (prog1 (romacs-agent--dequeue session next)
                     (romacs-agent--raise session (list :type 'error :text "A message was not sent: its text is not UTF-8")))))
        (when (eq (romacs-agent-item-held next) 'sending) (setf (romacs-agent-item-held next) nil))))))

(defun romacs-agent--stale-tools-p (session)
  "Whether SESSION's surviving harness needs fresh tool discovery.
An old manifest without a catalog gets one refresh.  Some clients
acknowledge a list change but keep sending the old tools to the model."
  (and (romacs-agent-restored-tools session)
       (eq (romacs-agent-state session) 'idle)
       (romacs-agent-queue session)
       (not (romacs-agent-item-held (car (romacs-agent-queue session))))
       (not (equal (romacs-agent-restored-tools session) (romacs-mcp-tool-catalog)))
       (romacs-agent--harness-quiet-p session)
       (with-demoted-errors "Cannot refresh agent tools: %S"
         (romacs-agent--check-resume session)
         t)))

(defun romacs-agent--stranded-p (session)
  "Whether SESSION needs to resume before its next turn.
Its working directory disappeared or its restored tool list is stale."
  (and (or (romacs-agent-queue session) (romacs-agent--pending-renewal-input session))
       (not (romacs-agent--per-turn-p session))
       (or (romacs-agent--cwd-gone-p session) (romacs-agent--stale-tools-p session))
       (not (romacs-agent--turn-under-way-p session))
       (romacs-agent--open-p session nil)))

(defun romacs-agent--dispatch (session)
  "Drain SESSION's eligible messages, deferring reentrant dispatch requests.
Resume a stranded harness before writing any queued message."
  (cond ((romacs-agent-dispatch session) (setf (romacs-agent-dispatch session) 'again))
        ((romacs-agent--stranded-p session) (romacs-agent--relaunch session))
        (t (setf (romacs-agent-dispatch session) 'busy)
           (unwind-protect
               (when-let* ((err (catch 'queued-write-failed
                                  (while (or (romacs-agent--dispatch-one session)
                                             (eq (romacs-agent-dispatch session) 'again))
                                    (setf (romacs-agent-dispatch session) 'busy)))))
                 (romacs-agent--raise session (list :type 'error :text (error-message-string err))))
             (setf (romacs-agent-dispatch session) nil)))))

;; Messages from other sessions that wait for a new turn go in one turn
;; (romacs#405): a turn each, a lane with a backlog would read its
;; parent's answers several turns late, each turn as long as its work.

(defun romacs-agent--joinable-p (session item)
  "Whether ITEM may go in one turn with others like it in SESSION's queue:
messages from other sessions waiting for a new turn, nothing else riding
on its write (no images, no hold's prompt, no row kept for a per-turn
harness, whose record names none), not sent first (an interrupt's), and
not held by its user; the dispatcher's own capture (`sending') is no hold."
  (and (eq (romacs-agent-item-kind item) 'next) (romacs-agent-item-messages item)
       (not (or (romacs-agent-item-images item) (romacs-agent-item-own item) (romacs-agent-item-token item)
                (romacs-agent-item-front item) (eq (romacs-agent-item-held item) t)
                (and (romacs-agent--keepable-p item) (romacs-agent--per-turn-p session))))))

(defun romacs-agent--queue-group-follower-p (session item results)
  "Whether ITEM can follow a queue head of SESSION's whose result flag is
RESULTS: one not encodable ends the group, let go as a head."
  (and (romacs-agent--joinable-p session item) (eq (romacs-agent--results-p item) results)
       (romacs-agent--encodable-p item)))

(defun romacs-agent--joined (parts)
  "PARTS, a queue group's wanted messages, as the one item written: the only
one as it is; else their texts and messages in order, each message with
its own text (results' text is the delivery's), named by the head's id."
  (if (null (cdr parts)) (car parts)
    (romacs-agent-item
     (mapconcat #'romacs-agent-item-text parts "\n\n")
     :kind 'next :id (romacs-agent-item-id (car parts))
     :messages (cl-loop for part in parts
                        append (mapcar (lambda (m) (if (plist-get m :text) m
                                                     (plist-put (copy-sequence m) :text (romacs-agent-item-text part))))
                                       (romacs-agent-item-messages part))))))

(defvar romacs-agent--dispatching nil
  "Sessions whose dispatch is due (`romacs-agent--dispatch-soon').")

(defun romacs-agent--dispatch-soon (session)
  "Dispatch SESSION's waiting messages once the editor is idle: after the
record being handled and the hooks it runs (a renewal taking its hold
first).  One timer for however many records come meanwhile."
  (when (and (or (romacs-agent-queue session) (romacs-agent--pending-renewal-input session))
             (not (memq session romacs-agent--dispatching)))
    (push session romacs-agent--dispatching)
    (run-at-time 0 nil (lambda ()
                         (setq romacs-agent--dispatching (delq session romacs-agent--dispatching))
                         (romacs-agent--dispatch session)))))

;;; Driver startup and queue progress

(defun romacs-agent--mark-ready (session)
  "Mark SESSION's driver ready, returning `dispatched' if it released the queue."
  (unless (plist-get (romacs-agent-driver-state session) :ready)
    (romacs-agent--apply-driver-state session '(:ready t))
    (let* ((before (romacs-agent-state session))
           (after (romacs-agent--ready-state before (romacs-agent-input-seq session)
                                             (romacs-agent-completed-seq session)
                                             (plist-get (romacs-agent-driver-state session) :turn-open)))
           (became-idle (and (eq after 'idle) (not (eq before after)))))
      (when became-idle (setf (romacs-agent-state session) 'idle))
      (unwind-protect (romacs-agent--dispatch session)
        ;; The reply to startup and the first queued send share one view update.
        (when (and became-idle (eq (romacs-agent-state session) 'idle))
          (romacs-agent--changed session)))
      'dispatched)))

(defun romacs-agent--step (session)
  "Advance SESSION's driver after catch-up and the last line's journal echo.
Return `dispatched' when startup released the queue."
  (let ((connection (romacs-agent-connection session)))
    (when-let* (((romacs-agent--live-p session))
                (next (romacs-agent--harness-get session :next))
                ((not (romacs-agent-startup-pending session)))
                ((process-live-p connection))
                (step (funcall next session))
                ;; A hook or directory instructions can wait for a file.
                ((romacs-agent--control-ready-p session connection)))
      (if (eq step :ready)
          (romacs-agent--mark-ready session)
        (let ((id (romacs-agent--step-id step)))
          (setf (romacs-agent-startup-pending session) id)
          (condition-case err (romacs-agent--line session step step)
            (error
             (when (and (eq connection (romacs-agent-connection session)) (eq id (romacs-agent-startup-pending session)))
               (setf (romacs-agent-startup-pending session) nil))
             (signal (car err) (cdr err)))))))))

(defun romacs-agent--advance (session &optional attached)
  "Drive SESSION's startup and release its queue.
On a new record, give observers a chance to take a hold before sending.
On ATTACHED, replay has finished and messages can go immediately."
  (let ((connection (romacs-agent-connection session)))
    (cond ((eq (romacs-agent--step session) 'dispatched) nil)
          (attached
           (when (romacs-agent--control-ready-p session connection)
             (romacs-agent--dispatch session)))
          ((eq (romacs-agent-loaded (romacs-agent-id session)) session)
           (romacs-agent--dispatch-soon session)))))

(defun romacs-agent--write (session item &optional joined)
  "Write ITEM, joining those of ids JOINED, to SESSION's harness: a per-turn
one's starts a turn."
  (if (romacs-agent--per-turn-p session)
      (romacs-agent--sent (lambda () (romacs-agent--turn session (romacs-agent-item-text item) (romacs-agent-item-images item)
                                                      (romacs-agent-item-messages item))))
    (romacs-agent--input session (romacs-agent-item-text item) (romacs-agent-item-images item)
                         (romacs-agent-item-messages item) (romacs-agent-item-own item) (romacs-agent-item-id item) joined
                         (romacs-agent--matching-skills session (romacs-agent-item-skills item)))))

(defun romacs-agent--open (session)
  "Start what lets SESSION's waiting messages go: a supervisor still
running is attached; a stopped harness is resumed once it has gone
\(`romacs-agent--sentinel' resumes it otherwise).  An ended harness is
not resumed by a message: `user-error' says to resume it."
  (cond ((romacs-agent--per-turn-p session))
        ((romacs-agent-stopped session)
         (cond ((process-live-p (romacs-agent-connection session)) (romacs-agent--finish-reap session t))
               ((or (gethash (romacs-agent-unit session) romacs-agent--unit-stops)
                    (eq (romacs-agent--session-host-tracking session) 'supervisor))
                (romacs-agent--resume-promised session))
               (t (romacs-agent-resume session t))))
        ((romacs-agent--ended-p session) (romacs-agent--message-ended session))
        ;; Its socket there: attached, else nothing listens on it.
        ((not (or (process-live-p (romacs-agent-connection session)) (eq (romacs-agent-state session) 'starting)
                  (processp (romacs-agent--attach session 0))))
         (romacs-agent--message-ended session))))

(defun romacs-agent--keep-settlement (session undo)
  "Keep SESSION's settlement in its manifest and record."
  (let ((seen (romacs-agent-done-seq session))
        (settled (unless undo romacs-agent--inactive-settlement))
        (copy (romacs-agent--replay-copy-p session)))
    (apply #'romacs-agent--manifest-put session "seenSeq" seen "settledSeq" (or settled :null)
           (when settled (list "resumeAt" :null "switch" :null)))
    (setf (romacs-agent-seen-seq session) seen
          (romacs-agent-settled-seq session) settled)
    (when (and settled (not copy)) (romacs-agent-mark (romacs-agent-id session) 'resume nil))))

(defun romacs-agent--release-restart (session restart)
  "Release only SESSION's own selection RESTART."
  (when (and restart (eq restart (gethash session romacs-agent--relaunching)))
    (remhash session romacs-agent--relaunching)))

(defun romacs-agent-settle (session &optional undo)
  "Settle SESSION until explicitly brought back, or bring it back with UNDO.
Settled, it no longer goes on from a usage limit: that message goes."
  (romacs-agent--keep-settlement session undo)
  (unless undo
    (dolist (item (cl-remove romacs-agent--limit-continue (romacs-agent-queue session)
                             :key #'romacs-agent-item-own :test-not #'equal))
      (romacs-agent--dequeue session item)))
  (when (and (not undo) (not (eq (plist-get (romacs-agent-pending-selection session) :state) 'resuming)))
    (romacs-agent--release-restart session (plist-get (romacs-agent-pending-selection session) :restart))
    (romacs-agent--cancel-select session)
    (setf (romacs-agent-pending-selection session) nil))
  ;; Its views follow, as they follow its events.
  (romacs-agent--raise session (list :type 'settled)))

(defun romacs-agent--admit (session item &optional first keep)
  "Put ITEM in SESSION's queue (FIRST: ahead of what waits), start what
lets it go, and dispatch.  Refused (`user-error', ITEM not kept) when
SESSION's harness ended: nothing sends it.  KEEP, for a message no sender
keeps (a tool's delivery): kept for the resume instead, the refusal said
on SESSION."
  (romacs-agent--check-item-input session item)
  (when (romacs-agent-item-user item)
    (setf (romacs-agent-item-skills item)
          (romacs-agent--draft-skills session (romacs-agent-item-text item) (romacs-agent-item-skills item))))
  ;; Sent into a turn under way: a steer of that turn alone.
  (when (and (eq (romacs-agent-item-kind item) 'now) (romacs-agent--turn-under-way-p session))
    (setf (romacs-agent-item-turn item) (romacs-agent-turns session)))
  (let ((kept (if first (romacs-agent--enqueue-first session item) (romacs-agent--enqueue session item))))
    (when (and (eq (car-safe kept) 'error) (romacs-agent-item-user item))
      (romacs-agent--dequeue session item t)
      (if (consp (cadr kept))
          (signal (caadr kept) (cdadr kept))
        (error "%s" (cadr kept)))))
  (if (not keep)
      (romacs-agent--opened session item)
    (condition-case err (romacs-agent--opened session)
      (error (romacs-agent--raise session (list :type 'error :text (error-message-string err))))))
  ;; A message to a settled session, from its user or another session,
  ;; brings it back: it is active again.  Romacs's own prompts do not.
  (when (and (or (romacs-agent-item-user item) (romacs-agent-item-messages item))
             (eql (romacs-agent-settled-seq session) romacs-agent--inactive-settlement))
    (romacs-agent-settle session t))
  item)

(defun romacs-agent--opened (session &optional item)
  "Start what lets SESSION's waiting messages go, and dispatch.  ITEM,
when given, is taken out of the queue should that fail, or its own write
or delivery fail: its sender keeps it, and sends it again.  Another
message's failure is not ITEM's: it is said on SESSION, a message whose
write failed stays first for its next chance, and ITEM waits behind it."
  (let ((romacs-agent--admitting-item item))
    (condition-case err
        (progn
          ;; Not while its selection changes or something holds it: that resumes it.
          (unless (or (romacs-agent-pending-selection session) (romacs-agent--held-p session t))
            (romacs-agent--open session))
          (romacs-agent--dispatch session))
      (error
       (when item (romacs-agent--dequeue session item))
       (signal (car err) (cdr err))))))

(defun romacs-agent-send (session text &optional delivered valid images messages user)
  "Send TEXT to SESSION's harness as the user's next message, then call
DELIVERED, when given: at once when it may go (`romacs-agent--may-write-p'),
into the turn under way when its harness takes that, else once it may.
VALID, when given, is asked as it goes: nil drops it.  IMAGES are the
files the user attached to it.  MESSAGES: it comes from other sessions
\(`romacs-agent--input').  USER: its user wrote it, theirs to change
while it waits.  `user-error' when its harness ended: resume it."
  (romacs-agent--admit session (romacs-agent-item text :images images :messages messages
                                                  :delivered delivered :valid valid :user user)))

(defun romacs-agent-send-later (session text &optional first images valid messages user)
  "Send TEXT to SESSION, with the attached IMAGES, as a turn of its own:
once the turn under way ends, now when none is; FIRST puts it ahead of
the messages already waiting.  VALID, when given, is asked before it
goes: nil drops it.  MESSAGES: from other sessions (`romacs-agent--input').
USER: its user wrote it, theirs to change while it waits."
  (romacs-agent--admit session (romacs-agent-item text :images images :messages messages :valid valid :kind 'next
                                                  :user user)
                       first))

(defun romacs-agent--enqueue-kept (session item)
  "Put ITEM first in SESSION's queue; return a function of THEN, which
calls THEN with the write's answer (`romacs-agent--keep-item') once ITEM
is kept, at once when it is already."
  (let ((answer nil) (waiting nil))
    (romacs-agent--enqueue-first session item (lambda (written)
                                                (setq answer written)
                                                (mapc (lambda (then) (funcall then written)) (nreverse waiting))))
    (lambda (then) (if answer (funcall then answer) (push then waiting)))))

(defun romacs-agent--go-on (session)
  "SESSION, moved on at its usage limit, goes on: what lets its
continuation go is started (`romacs-agent--opened'), a harness the move
stopped resumed, as when a restart applied the move as it loaded.  A
selection's restart under way brings it back itself."
  (when (and (eq (romacs-agent-loaded (romacs-agent-id session)) session)
             (romacs-agent--goes-on-p session))
    (condition-case err (romacs-agent--opened session)
      (error (romacs-agent--raise session (list :type 'error :text (error-message-string err)))))))

(defun romacs-agent--enqueue-first (session item &optional done)
  "Put ITEM ahead of what waits for SESSION's harness; DONE as
`romacs-agent--keep-item' says."
  (setf (romacs-agent-item-front item) t)
  (unless (romacs-agent-item-position item)
    (setf (romacs-agent-item-position item)
          (if (romacs-agent-queue session) (- (romacs-agent-item-position (car (romacs-agent-queue session))) 1e-3)
            (float-time))))
  (push item (romacs-agent-queue session))
  (cl-incf (romacs-agent-queue-length session))
  (unless (romacs-agent-queue-tail session) (setf (romacs-agent-queue-tail session) (romacs-agent-queue session)))
  (prog1 (romacs-agent--keep-item session item done)
    (unless romacs-agent--queue-quiet (romacs-agent--changed session))))

(defun romacs-agent--enqueue (session item)
  (unless (romacs-agent-item-position item)
    (setf (romacs-agent-item-position item)
          ;; The time it came, after the last one waiting whatever the clock says.
          (if (romacs-agent-queue session)
              (max (float-time) (+ (romacs-agent-item-position (car (romacs-agent-queue-tail session))) 1e-3))
            (float-time))))
  (cl-incf (romacs-agent-queue-length session))
  (let ((cell (list item)))
    (if (romacs-agent-queue session)
        (setcdr (romacs-agent-queue-tail session) cell)
      (setf (romacs-agent-queue session) cell))
    (setf (romacs-agent-queue-tail session) cell))
  (prog1 (romacs-agent--keep-item session item)
    (unless romacs-agent--queue-quiet (romacs-agent--changed session))))

(defun romacs-agent--restored-order (waiting kept)
  "Insert KEPT after front items in WAITING, assigning positions in order."
  (if (null waiting) kept
    (let* ((cut (1+ (or (cl-position-if #'romacs-agent-item-front waiting :from-end t) -1)))
           (order (append (seq-take waiting cut) kept (seq-drop waiting cut)))
           (place (- (apply #'min (mapcar #'romacs-agent-item-position order)) 1e-3)))
      (dolist (item order)
        (setf (romacs-agent-item-position item) (setq place (+ place 1e-3))))
      order)))

(defun romacs-agent--rebuild-queue (session order)
  "Install SESSION's already kept messages in ORDER without re-saving them."
  (setf (romacs-agent-queue session) order
        (romacs-agent-queue-tail session) (last order)
        (romacs-agent-queue-length session) (length order))
  (unless romacs-agent--queue-quiet (romacs-agent--changed session)))

(defun romacs-agent--dequeue (session item &optional skip-unkeep)
  "Take ITEM (by identity) out of SESSION's queue; non-nil when it was there.
When SKIP-UNKEEP is non-nil, the caller handles the durable record."
  (when (memq item (romacs-agent-queue session))
    (if (eq item (car (romacs-agent-queue session)))
        ;; The head, as a write takes it: at once.
        (unless (setf (romacs-agent-queue session) (cdr (romacs-agent-queue session)))
          (setf (romacs-agent-queue-tail session) nil))
      (setf (romacs-agent-queue session) (delq item (romacs-agent-queue session))
            (romacs-agent-queue-tail session) (last (romacs-agent-queue session))))
    (cl-decf (romacs-agent-queue-length session))
    (unless skip-unkeep (romacs-agent--unkeep-items session (list item)))
    (romacs-agent--draft-gone item)
    (romacs-agent--run-hook 'romacs-agent-dequeued-functions session item)
    (unless romacs-agent--queue-quiet (romacs-agent--changed session))
    t))

;;; The queue as its user changes it

(defun romacs-agent-queue-own-p (item)
  "Whether ITEM, waiting, is its user's own message, all data, not being
written: one they may edit, move or drop.  Only one its user wrote in a
chat (USER) is: another session's message, Romacs's own prompt or a
message it makes, or one a caller waits on (DELIVERED, VALID), is not."
  (and (romacs-agent-item-user item) (romacs-agent--keepable-p item)
       (not (romacs-agent-item-messages item)) (not (romacs-agent-item-own item))
       (not (memq (romacs-agent-item-held item) '(sending written)))))

(defun romacs-agent--queue-mine (session item)
  "Whether ITEM waits for SESSION and is its user's to change."
  (and (memq item (romacs-agent-queue session)) (romacs-agent-queue-own-p item)))

(defun romacs-agent-queue-hold (session item held)
  "Hold ITEM, waiting for SESSION, while its user edits it (HELD non-nil),
or let it go: held, it and what waits behind it wait.  Nil when ITEM is
no longer waiting, or not its user's to change."
  (when (romacs-agent--queue-mine session item)
    (setf (romacs-agent-item-held item) held)
    (unless held (romacs-agent--dispatch-soon session))
    (romacs-agent--changed session)
    t))

(defun romacs-agent-queue-edit (session item text)
  "Change ITEM to TEXT in SESSION, saved with it, and release its hold.
Return nil if ITEM is gone or not editable.  Signal a storage error."
  (when (romacs-agent--queue-mine session item)
    (romacs-agent--compact-input session text (romacs-agent-item-images item))
    (let* ((inhibit-quit t) (changed nil)
           (skills (romacs-agent--draft-skills session text (romacs-agent-item-skills item)))
           (swap (lambda () (cl-rotatef text (romacs-agent-item-text item))
                   (cl-rotatef skills (romacs-agent-item-skills item)))))
      (romacs-agent-store-queued-amend
       (romacs-agent-id session) (list item)
       (lambda () (when (setq changed (romacs-agent--queue-mine session item)) (funcall swap) (list item)))
       (lambda () (when changed (funcall swap))))
      (when changed
        (romacs-agent--draft-edited session item)
        (romacs-agent-queue-hold session item nil)))))

(defun romacs-agent-queue-drop (session item &optional signal-failure)
  "Take ITEM out of SESSION's queue, unsent, its kept record with it.
Return nil if ITEM is gone, not editable or the delete failed.
With SIGNAL-FAILURE, signal a user error on a failed delete."
  (when (romacs-agent--queue-mine session item)
    (let* ((inhibit-quit t) (unkept (romacs-agent--unkeep-items session (list item))))
      (if (eq (car-safe unkept) 'error)
          (progn
            (funcall (if signal-failure #'user-error #'message) "Message still queued: %s"
                     (if (consp (cadr unkept)) (error-message-string (cadr unkept)) (cadr unkept)))
            nil)
        (when (romacs-agent--dequeue session item t)
          (romacs-agent--dispatch-soon session)
          (romacs-agent--changed session)
          t)))))

(defun romacs-agent--swap-queued (session item other)
  "Exchange ITEM and OTHER, their positions and front flags, in SESSION's queue."
  (cl-rotatef (romacs-agent-item-position item) (romacs-agent-item-position other))
  (cl-rotatef (romacs-agent-item-front item) (romacs-agent-item-front other))
  (let ((here (memq item (romacs-agent-queue session))) (there (memq other (romacs-agent-queue session))))
    (when (and here there) (setcar here other) (setcar there item))))

(defun romacs-agent--queue-neighbour (session item delta)
  "The message DELTA places from ITEM in SESSION's queue, not being sent
itself, if ITEM is its user's to change places with it now; else nil."
  (when-let* (((romacs-agent--queue-mine session item))
              (queue (romacs-agent-queue session)) (to (+ (cl-position item queue) delta)) ((<= 0 to))
              (other (nth to queue)) ((not (memq (romacs-agent-item-held other) '(sending written)))))
    other))

(defun romacs-agent-queue-move (session item delta)
  "Move ITEM by DELTA in SESSION's queue, saving both positions with it.
Return nil if ITEM is gone, not editable or the new place is out of bounds.
Signal a storage error, the queue unchanged."
  (when-let* ((other (romacs-agent--queue-neighbour session item delta)))
    (let ((inhibit-quit t) (moved nil))
      (romacs-agent-store-queued-amend
       (romacs-agent-id session) (list item other)
       (lambda () (when (setq moved (romacs-agent--queue-neighbour session item delta))
                    (romacs-agent--swap-queued session item moved)
                    (list item moved)))
       (lambda () (when moved (romacs-agent--swap-queued session item moved))))
      (when moved
        (romacs-agent--dispatch-soon session)
        (romacs-agent--changed session)
        t))))

(defun romacs-agent--clear-queue (session)
  "Take every message out of SESSION's queue, and every one kept for it,
loaded or not."
  ;; A reserved write belongs to its writer until it returns.  Preparation
  ;; also marks items sending, but the cancelled gate will refuse them.
  (let ((reserved (romacs-agent--queued-id-set (romacs-agent--outstanding-ids session))))
    (dolist (item (romacs-agent-queue session))
      (unless (and (eq (romacs-agent-item-held item) 'sending)
                   (or (romacs-agent--per-turn-p session) (and reserved (gethash (romacs-agent-item-id item) reserved))))
        (romacs-agent--dequeue session item))))
  (romacs-agent-store-queued-clear (romacs-agent-id session))
  (romacs-agent-mark (romacs-agent-id session) 'queued nil))

(setq romacs-agent--advance-function #'romacs-agent--advance)

(provide 'romacs-agent-queue)
;;; romacs-agent-queue.el ends here
