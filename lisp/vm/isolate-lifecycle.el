;;; isolate-lifecycle.el --- An isolate's lifecycle, carried out  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; The one edge that carries out what isolate-transition.el decides,
;; `romacs--isolate-run': every signal, ending mark, frame, settlement and
;; follow-up of a whole batch first, and only then the futures' callbacks
;; and `isolate-error-functions', each whatever an earlier one signals.
;; A quit waits for the effects too, and can stop a callback only.
;; So no callback ever sees an isolate halfway through a change, and none
;; can cut one short.  Not in GNU.

;;; Code:

;;;; What is known of an isolate

(defun romacs--isolate-lingering-p (zygote)
  "Whether ZYGOTE (an isolate) lingers: it has children running a job.
None dies before it does, so it waits for them; an idle child (a spare)
is no reason to."
  (> (romacs--isolate-busy-children zygote) 0))

(defun romacs--isolate-facts (isolate)
  "What `romacs--isolate-transition' knows of ISOLATE now, a plist: :role,
:phase, :signal (the last sent since it began ending), :forked (its pid
is known), :pending (it has calls), :spent (a job changed its features,
or it took its one job), :lingering (a zygote with busy children,
`romacs--isolate-lingering-p') and :child (a job child)."
  (let ((role (romacs--isolate-get isolate :role)))
    (list :role role :phase (romacs--isolate-get isolate :state) :signal (cdr (romacs--isolate-get isolate :ending))
          :forked (and (romacs--isolate-pid (romacs--isolate-id isolate)) t)
          :pending (and (romacs--isolate-get isolate :pending) t)
          :spent (and (romacs--isolate-get isolate :tainted) t)
          :lingering (and (eq role 'zygote) (romacs--isolate-lingering-p isolate))
          :child (and (eq role 'job) (romacs--isolate-get isolate :zygote) t))))

;;;; The edge

(defvar romacs--timer-borrows)

(defun romacs--isolate-resolve (future state value)
  "Resolve FUTURE as STATE with VALUE and run its callbacks once the
batch's effects are done (`romacs--isolate-call-batched')."
  (romacs--isolate-call-batched
   (lambda ()
     (let ((resolved (romacs--isolate-mark-resolved future state value)))
       (when (cdr resolved)
         (romacs--isolate-defer (lambda () (romacs--isolate-notify resolved))))))))

(defun romacs--isolate-mark-resolved (future state value)
  "Resolve FUTURE as STATE with VALUE, waking the turns parked on isolate
waits, running none of its callbacks but the pool's own
\(`romacs--isolate-on-settled'): \(FUTURE . CALLBACKS), them in
order, for `romacs--isolate-notify'; nil when it was resolved already."
  (when (eq (aref future 3) 'pending)
    (let* ((own (assq 'settled (aref future 5)))
           (callbacks (reverse (delq own (aref future 5)))))
      (aset future 3 state)
      (aset future 4 value)
      (aset future 5 nil)
      (romacs--isolate-wake)
      (when own (funcall (cdr own) future))
      (cons future callbacks))))

(defun romacs--isolate-on-settled (future function)
  "Call FUNCTION with pending FUTURE as it is resolved: an effect of the
batch that resolves it, before the waiting jobs are dispatched and where
no quit comes.  A future has one at most."
  (aset future 5 (cons (cons 'settled function) (aref future 5))))

(defun romacs--isolate-notify (resolved)
  "Run the callbacks RESOLVED, from `romacs--isolate-mark-resolved', names."
  (romacs--isolate-each (lambda (callback) (romacs--isolate-call-out callback (car resolved))) (cdr resolved)))

(defun romacs--isolate-call-out (function &rest args)
  "Call FUNCTION, a callback or a hook's run, with ARGS after a batch's
effects: a quit ends it alone, unless the batch's caller held quits.  It
is not the command's whose wait runs it, nor a timer's: a buffer it edits
is its own until it ends, its waits included."
  (let ((inhibit-quit romacs--isolate-caller-inhibit)
        (romacs--timer-borrows nil))
    (apply 'romacs--call-in-claim-scope function args)))

(defun romacs--isolate-defer (thunk)
  "Run THUNK once the running batch's effects are done (`romacs--isolate-batch')."
  (setcar romacs--isolate-batch (cons thunk (car romacs--isolate-batch))))

(defun romacs--isolate-run-deferred (batch)
  "Run what BATCH deferred (`romacs--isolate-defer'), in order."
  (romacs--isolate-each #'funcall (nreverse (car batch))))

(defun romacs--isolate-step (isolate event)
  "Carry out EVENT on ISOLATE (`romacs--isolate-run'): the children a
synchronous kill signalled, else non-nil when EVENT changed anything."
  (romacs--isolate-run (list (cons isolate event))))

(defun romacs--isolate-run (queue)
  "Carry out the transitions of QUEUE, a list of (ISOLATE . EVENT), in
order, each with the events it leads to: every effect of all of them,
then the futures' callbacks and the hooks, every one whatever an
earlier one signals.  Inside a batch's effects, it joins that batch.  The
first transition's value (`romacs--isolate-step')."
  (romacs--isolate-call-batched (lambda () (romacs--isolate-run-items queue))))

(defun romacs--isolate-call-batched (function)
  "FUNCTION's value, the callbacks it leads to run once it is done: in a
batch of its own, or the one running (`romacs--isolate-batch').  No quit
comes but in a callback (`romacs--isolate-call-out'): one could lose a job
between two owners, or the callbacks still to run."
  (if romacs--isolate-batch
      (funcall function)
    (let ((romacs--isolate-caller-inhibit inhibit-quit) (inhibit-quit t) (batch (list nil)))
      (unwind-protect
          (let ((romacs--isolate-batch batch)) (funcall function))
        (romacs--isolate-run-deferred batch)))))

(defun romacs--isolate-run-items (queue)
  "Carry out QUEUE's transitions into the running batch: the first
transition's value."
  (let ((value nil) (first t))
    (dolist (item queue value)
      (let ((done (romacs--isolate-collect (car item) (cdr item))))
        (when first (setq value (car done) first nil))
        (dolist (thunk (cdr done)) (romacs--isolate-defer thunk))))))

(defun romacs--isolate-collect (isolate event)
  "Carry out EVENT's transition on ISOLATE and those it leads to, running
no callback: (VALUE . LATER), LATER the thunks that notify and report
them, those of the events it led to (a dead zygote's children, say)
before its own."
  (let ((out (romacs--isolate-apply isolate event)) (later nil))
    (dolist (follow (aref out 1))
      (setq later (append later (cdr (romacs--isolate-collect (car follow) (cdr follow))))))
    (cons (aref out 0) (append later (aref out 2)))))

(defun romacs--isolate-apply (isolate event)
  "Carry out EVENT's transition on ISOLATE, running no callback: [VALUE
FOLLOW-UPS LATER], FOLLOW-UPS the (ISOLATE . EVENT) it leads to, LATER
the thunks that notify and report it."
  (let* ((plan (romacs--isolate-transition (romacs--isolate-facts isolate) event))
         ;; [VALUE FOLLOW-UPS LATER CHILDREN]
         (out (vector (and plan t) nil nil nil)))
    ;; Every state a transition enters is one of a worker on its way out.
    (when (car plan)
      (romacs--isolate-put isolate :state (car plan))
      (romacs--isolate-leave (romacs--isolate-id isolate)))
    (dolist (effect (cdr plan))
      (romacs--isolate-effect isolate event effect out))
    (aset out 1 (nreverse (aref out 1)))
    (aset out 2 (nreverse (aref out 2)))
    out))

(defun romacs--isolate-effect (isolate event effect out)
  "Carry out EFFECT of EVENT on ISOLATE, into OUT (`romacs--isolate-apply')."
  (let ((id (romacs--isolate-id isolate)) (kind (car effect)))
    (cond ((eq kind 'signal)
           (condition-case nil (romacs--isolate-signal id (nth 1 effect)) (error nil)))
          ((eq kind 'end) (romacs--isolate-end-mark isolate (nth 1 effect)))
          ((eq kind 'post)
           ;; A worker gone, or not reading, gets no bye: its death, or its
           ;; deadline, ends it in any case.
           (condition-case nil (romacs--isolate-post id 'bye 0 nil) (isolate-error nil)))
          ((eq kind 'kill-wait) (romacs--isolate-kill-wait isolate (nth 1 effect) out))
          ((eq kind 'hup) (aset out 3 (romacs--isolate-signal-children id)))
          ((eq kind 'forget)
           (romacs--isolate-forget-role isolate)
           ;; Out of the dispatch before any callback runs: a pump a
           ;; callback makes cannot handle this death again.
           (setq romacs--isolates (delq isolate romacs--isolates)))
          ((eq kind 'close) (romacs--isolate-close id))
          ((eq kind 'forget-role) (romacs--isolate-forget-role isolate))
          ((eq kind 'taint) (romacs--isolate-put isolate :tainted t))
          ((eq kind 'forget-world) (romacs--isolate-forget-world (nth 1 effect) (nth 2 effect)))
          ((memq kind '(retire-children orphan-children zygote-gone spent-check))
           (romacs--isolate-follow isolate effect out))
          (t (romacs--isolate-effect-later isolate event effect out)))))

(defun romacs--isolate-effect-later (isolate event effect out)
  "Carry out EFFECT of EVENT on ISOLATE that callbacks or hooks hear:
settle its futures now, and queue in OUT what is to run once the whole
batch is done."
  (let ((kind (car effect)))
    (cond ((eq kind 'settle)
           (let* ((state (nth 1 effect)) (data (nth 2 effect))
                  (resolved (romacs--isolate-take-settled
                             isolate state (if (eq state 'error) data (list isolate data)))))
             (romacs--isolate-later out (lambda () (romacs--isolate-each #'romacs--isolate-notify resolved)))))
          ((eq kind 'reply) (romacs--isolate-reply-effect isolate (cdr effect) out))
          ((eq kind 'resubmit)
           (let ((pending (romacs--isolate-get isolate :pending)))
             (romacs--isolate-put isolate :pending nil)
             ;; Queued elsewhere now; one that cannot be settles, notified
             ;; with the batch (`romacs--isolate-resolve').
             (romacs--isolate-each (lambda (entry) (romacs--isolate-resubmit-or-fail (cdr entry))) pending)))
          ((eq kind 'hook)
           (let ((condition (nth 1 effect))
                 (data (list (nth 2 effect) (and (nth 3 effect) (aref out 3)))))
             (romacs--isolate-later
              out (lambda () (romacs--isolate-call-out #'run-hook-with-args 'isolate-error-functions isolate condition data)))))
          (t (error "No isolate effect %S for %S" effect event)))))

(defun romacs--isolate-reply-effect (isolate reply out)
  "Effect `reply' of ISOLATE: REPLY, (GENERATION KIND PAYLOAD), resolves
its call GENERATION as KIND says (`result', `error', or `requeue': run it
elsewhere), notified in OUT; a call no longer pending is no news."
  (let ((entry (assq (nth 0 reply) (romacs--isolate-get isolate :pending))) (kind (nth 1 reply)))
    (when entry
      (romacs--isolate-put isolate :pending (delq entry (romacs--isolate-get isolate :pending)))
      (romacs--isolate-put isolate :deadline nil)
      (if (eq kind 'requeue)
          (romacs--isolate-resubmit-or-fail (cdr entry))
        (let ((one (romacs--isolate-mark-resolved (cdr entry) (if (eq kind 'result) 'done 'error) (nth 2 reply))))
          (romacs--isolate-later out (lambda () (romacs--isolate-notify one))))))))

(defun romacs--isolate-later (out thunk)
  "Queue THUNK in OUT to run once the batch's effects are done."
  (aset out 2 (cons thunk (aref out 2))))

(defun romacs--isolate-follow (isolate effect out)
  "Queue in OUT the events EFFECT of ISOLATE leads to: its idle job
children retired with it, a dead zygote's busy children dead with it
\(with its death's cause), its zygote told a child is gone, a one-job
worker checked for its end."
  (let ((push (lambda (other event) (aset out 1 (cons (cons other event) (aref out 1)))))
        (kind (car effect)) (cause (nth 1 effect)))
    (cond ((eq kind 'spent-check) (funcall push isolate '(spent)))
          ((eq kind 'zygote-gone)
           (let ((zygote (aref (romacs--isolate-get isolate :zygote) 1)))
             (when (memq zygote romacs--isolates) (funcall push zygote '(child-gone)))))
          (t
           (dolist (child (copy-sequence romacs--isolates))
             (when (and (eq (romacs--isolate-get child :role) 'job) (eq (aref (romacs--isolate-get child :zygote) 1) isolate))
               (cond ((eq kind 'retire-children) (funcall push child '(retire)))
                     ((not (romacs--isolate-get child :pending)))
                     ((romacs--isolate-pid (romacs--isolate-id child)) (funcall push child `(orphaned ,cause)))
                     ;; A child never reported was never released, so it
                     ;; ran nothing: its job runs elsewhere, unless the
                     ;; session ends.
                     ((eq cause 'shutdown) (funcall push child '(death isolate-killed nil shutdown)))
                     ;; Its zygote is of another build: so would any be.
                     ((eq (car-safe cause) 'refused) (funcall push child `(death isolate-refused ,(cdr cause))))
                     (t (funcall push child '(death isolate-died nil))))))))))

(defun romacs--isolate-forget-world (reason world)
  "Forget WORLD, which a worker could not adopt for REASON, when
`isolate-world' still names it: later workers boot from source
\(`romacs--isolate-boot-arguments'), none of them refused again.  A live
image, WORLD (live . GENERATION), is no world: that generation is not
adopted again (`romacs--live-image-refused'), and the world stays."
  (cond ((eq (car-safe world) 'live) (setq romacs--live-image-refused (cdr world)))
        ((equal isolate-world world)
         (setq isolate-world nil romacs--isolate-world-refusal (list reason world)))))

(defun romacs--isolate-end-mark (isolate signal)
  "ISOLATE ends by itself from now, SIGNAL (nil, 15, 9) the last sent it:
the deadlines look again `isolate-kill-timeout' later, unless SIGNAL is
9, the last there is."
  (romacs--isolate-put isolate :ending (cons (float-time) signal))
  (unless (eql signal 9)
    (romacs--isolate-wake-at (+ (float-time) isolate-kill-timeout))))

(defun romacs--isolate-kill-wait (isolate cause out)
  "Kill ISOLATE and wait for its end: SIGTERM,
then SIGKILL after `isolate-kill-timeout'.  Its death, with CAUSE,
follows in OUT, with the children it reported signalled; they are OUT's
value too."
  (let ((id (romacs--isolate-id isolate)))
    (romacs--isolate-signal id 15)
    (let ((end (+ (float-time) isolate-kill-timeout)))
      (while (and (null (romacs--isolate-reap id)) (< (float-time) end))
        (romacs--isolate-wait 0.02)))
    (unless (romacs--isolate-reap id)
      (romacs--isolate-signal id 9)
      (while (null (romacs--isolate-reap id))
        (romacs--isolate-wait 0.02)))
    (let ((children (romacs--isolate-signal-children id)))
      (aset out 0 children)
      (aset out 1 (cons (list isolate 'death 'isolate-killed children cause) (aref out 1))))))

(provide 'isolate-lifecycle)
;;; isolate-lifecycle.el ends here
