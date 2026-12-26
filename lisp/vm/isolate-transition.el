;;; isolate-transition.el --- What an isolate's lifecycle decides  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Purity: core

;;; Commentary:

;; Every change to a worker isolate's life, a zygote's included
;; (lisp/vm/isolate.el), is one transition, `romacs--isolate-transition':
;; from what is known of the isolate now and what happened, its next phase
;; and the effects to carry out.  isolate-lifecycle.el carries them out.
;; Beside it, whether one more worker may begin (`romacs--isolate-admission'),
;; and what runs inside a worker: its loop's rounds
;; (`romacs--isolate-round-plan') and a status pass's recovery
;; (`romacs--process-status-row').  Not in GNU.

;;; Code:

;;;; The transition

(defun romacs--isolate-transition (state event)
  "ISOLATE's next phase and effects, (PHASE . EFFECTS), for EVENT, a list
\(NAME ARGS...), given STATE, a plist from `romacs--isolate-facts'; nil
when EVENT changes nothing.  PHASE nil keeps the phase.  EFFECTS are in
the order the edge (`romacs--isolate-run') carries them out."
  (let ((name (car event)))
    (cond ((eq name 'kill) (romacs--isolate-on-kill state))
          ((eq name 'end) (if (plist-get state :pending)
                              (romacs--isolate-on-end-busy state)
                            (romacs--isolate-on-retire state)))
          ((eq name 'retire) (romacs--isolate-on-retire state))
          ((eq name 'deadline) (romacs--isolate-on-deadline state))
          ((eq name 'answered) (romacs--isolate-on-answered state (cdr event)))
          ((eq name 'spent) (romacs--isolate-on-spent state))
          ;; Only a job child has a memory budget to end for.
          ((eq name 'memory)
           (and (eq (plist-get state :role) 'job) `(retired (end nil) (settle error ,(nth 1 event)))))
          ((eq name 'orphaned) (romacs--isolate-on-orphaned (nth 1 event)))
          ((eq name 'refuse) (romacs--isolate-on-refuse state (nth 1 event) (nth 2 event)))
          ((memq name '(hello-refused world-refused)) (romacs--isolate-on-hello-refused state event))
          ;; A death is delivered once: a dead one hears no other.
          ((eq name 'death) (and (not (eq (plist-get state :phase) 'dead))
                                 (romacs--isolate-on-death state (cdr event))))
          ((eq name 'child-gone) (romacs--isolate-on-child-gone state))
          ((eq name 'shutdown) (romacs--isolate-on-shutdown state)))))

(defun romacs--isolate-kills-later-p (state)
  "Whether STATE's isolate is killed without waiting for it: a job child
its zygote has not reported (it has nothing to signal yet)."
  (and (eq (plist-get state :role) 'job) (not (plist-get state :forked))))

(defun romacs--isolate-on-kill (state &optional cause)
  "`kill': a live isolate that is killed later ends as a busy one does
\(`romacs--isolate-on-end-busy'); any other is killed and waited for
\(`kill-wait'), its death carrying CAUSE (`shutdown', or nil)."
  (cond ((romacs--isolate-kills-later-p state) (romacs--isolate-on-end-busy state))
        ((eq (plist-get state :phase) 'live) `(killed (kill-wait ,cause)))))

(defun romacs--isolate-on-end-busy (state)
  "`end' of a live isolate that has calls: signalled and not waited for,
its calls settled and the kill reported now, its death no more news.
SIGTERM, then SIGKILL at its deadline; a zygote gets SIGKILL at once,
since one that lingers for its children has no deadline.  The jobs of
children a zygote never forked run elsewhere once its death is delivered:
until then one may have been forked and not yet reported."
  (when (eq (plist-get state :phase) 'live)
    (let ((signal (if (eq (plist-get state :role) 'zygote) 9 15)))
      `(retired (signal ,signal) (end ,signal)
                ,@(and (plist-get state :child) '((zygote-gone)))
                (settle isolate-killed nil) (hook isolate-killed nil nil)))))

(defun romacs--isolate-on-retire (state)
  "`retire': a live isolate running nothing ends by itself after `bye';
a zygote retires its idle children with it."
  (when (and (eq (plist-get state :phase) 'live) (not (plist-get state :pending)))
    (append '(retired (end nil) (post bye))
            (and (eq (plist-get state :role) 'zygote) '((retire-children))))))

(defun romacs--isolate-on-deadline (state)
  "`deadline': a retired isolate's end is overdue: SIGTERM, then SIGKILL.
A zygote lingering for its children has no deadline: it ends after them."
  (let ((signal (plist-get state :signal)))
    (when (and (eq (plist-get state :phase) 'retired) (not (eql signal 9))
               (not (plist-get state :lingering)))
      (let ((next (if signal 9 15)))
        `(nil (signal ,next) (end ,next))))))

(defun romacs--isolate-on-answered (state reply)
  "`answered' with REPLY, (KIND GENERATION VALUE), a worker's result or
error for a call: a job child marked ending (its zygote told), a worker
whose features changed tainted, the call resolved, or queued again
elsewhere when a worker retired before running it, and
a one-job worker checked for its end, all before any callback runs."
  (let* ((kind (nth 0 reply)) (value (nth 2 reply))
         (role (plist-get state :role))
         (live-job (and (eq role 'job) (eq (plist-get state :phase) 'live)))
         (requeue (and (eq kind 'error) (eq (car-safe (car value)) 'isolate-retired))))
    (cons (and live-job 'retired)
          (append (and live-job '((end nil) (zygote-gone)))
                  (and (nth 1 value) '((taint)))
                  `((reply ,(nth 1 reply) ,(if requeue 'requeue kind) ,(car value)))
                  (and (memq role '(pool fresh)) '((spent-check)))))))

(defun romacs--isolate-on-spent (state)
  "`spent': a worker the pool made that took its one job and has no call
left retires (`romacs--isolate-on-retire')."
  (and (memq (plist-get state :role) '(pool fresh)) (plist-get state :spent)
       (romacs--isolate-on-retire state)))

(defun romacs--isolate-on-orphaned (cause)
  "`orphaned': a busy forked job child whose zygote died gets SIGKILL and
its calls settle as the zygote's death (`isolate-died'); under CAUSE
`shutdown', as killed with the rest; under CAUSE (refused . DATA), its
zygote of another build refused at its hello, with that refusal."
  (let* ((refused (eq (car-safe cause) 'refused))
         (condition (cond ((eq cause 'shutdown) 'isolate-killed) (refused 'isolate-refused) (t 'isolate-died)))
         (data (and refused (cdr cause))))
    `(retired (signal 9) (end nil) (settle ,condition ,data) (hook ,condition ,data nil))))

(defun romacs--isolate-on-refuse (state reason current)
  "`refuse': a zygote whose preparation failed for REASON ends; when it is
CURRENT, its features' zygote still, `isolate-error-functions' hears it."
  (let ((end (romacs--isolate-transition state '(end))))
    (if current
        (append (or end (list nil)) `((hook isolate-zygote-refused ,reason nil)))
      end)))

(defun romacs--isolate-on-hello-refused (state event)
  "`hello-refused' (DATA, its hello's mismatch and text) or
`world-refused' (REASON WORLD, the world it could not adopt): a live
worker gets SIGKILL and is not waited for, its calls settle with
`isolate-refused' or `isolate-world-unavailable', the refusal is
reported, and its death arrives later as any death does.  It is no
zygote or spare from now (its role forgotten).  A world refused is
forgotten first, so later workers boot from source and a zygote's queued
jobs run there; a zygote of another build fails its queued jobs with the
refusal, since any other would be refused too."
  (when (eq (plist-get state :phase) 'live)
    (let* ((world (eq (car event) 'world-refused))
           (condition (if world 'isolate-world-unavailable 'isolate-refused))
           (data (if world (cdr event) (nth 1 event))))
      ;; A worker that never served is no zygote or spare from now: its
      ;; role goes at once, its record when its death comes.
      (append '(retired)
              (and world `((forget-world ,@(cdr event))))
              '((forget-role) (signal 9) (end 9))
              (and (not world) (eq (plist-get state :role) 'zygote)
                   `((orphan-children (refused ,@data))))
              (if world
                  `((settle isolate-world-unavailable ,data))
                `((settle isolate-refused ,data)))
              `((hook ,condition ,data nil))))))

(defun romacs--isolate-on-death (state death)
  "`death' with DEATH, (CONDITION DATA CAUSE): its reported subprocess
groups get SIGHUP, it is forgotten, a zygote's busy children die with it
\(with CAUSE), its calls settle (a job child never forked runs
elsewhere), and the death is reported unless it was retired or a spare
that took no job."
  (let ((role (plist-get state :role)) (phase (plist-get state :phase))
        (condition (nth 0 death)) (data (nth 1 death)))
    (cons (if (memq phase '(killed retired)) nil 'dead)
          (append '((hup) (forget) (close))
                  (and (eq role 'zygote) `((orphan-children ,(nth 2 death))))
                  (and (plist-get state :child) '((zygote-gone)))
                  (if (and (eq role 'job) (eq condition 'isolate-died) (not (plist-get state :forked)))
                      '((resubmit))
                    `((settle ,condition ,data)))
                  (unless (or (eq phase 'retired) (and (eq role 'job) (not (plist-get state :pending))))
                    `((hook ,condition ,data t)))))))

(defun romacs--isolate-on-child-gone (state)
  "`child-gone': one of a retired zygote's children died or ended its
job: once none is left it lingers for, its end is due
`isolate-kill-timeout' from the last (it has no deadline while it lingers)."
  (when (and (eq (plist-get state :phase) 'retired) (null (plist-get state :signal)))
    '(nil (end nil))))

(defun romacs--isolate-on-shutdown (state)
  "`shutdown': every retired isolate, and every live zygote or job child
its zygote has not reported, gets SIGKILL now and is not waited for, its
subprocess groups SIGHUP, its role forgotten, and a live one's calls
settled; any other live worker is killed as `kill' does, its death
carrying the cause.  A shutdown ends job children before their zygotes
\(`romacs--isolate-shutdown-order'), so none runs elsewhere."
  (let ((phase (plist-get state :phase)))
    (cond ((eq phase 'retired) '(nil (forget-role) (signal 9) (end 9) (hup)))
          ((not (eq phase 'live)) nil)
          ((or (romacs--isolate-kills-later-p state) (eq (plist-get state :role) 'zygote))
           '(retired (forget-role) (signal 9) (end 9) (hup) (settle isolate-killed nil) (hook isolate-killed nil nil)))
          (t (romacs--isolate-on-kill state 'shutdown)))))

;;;; Admission

(defun romacs--isolate-admission (kind count limit ending room)
  "Whether one more worker process of KIND may begin, COUNT running of
LIMIT, ENDING whether one is on its way out, ROOM whether the pool's
memory fits: `admit', `wait' (the room comes at an end) or `evict' (end
an idle worker for it)."
  (cond ((and (or (null limit) (<= (1+ count) limit)) (or (not (eq kind 'start)) (not ending) room)) 'admit)
        (ending 'wait)
        (t 'evict)))

;;;; A worker's round and a status pass

(defun romacs--isolate-round-plan (facts)
  "The steps of a worker's round, in order, given FACTS, a plist: :zygote
\(it only forks).  A round takes its calls once, at its head, then runs
one batch of process output and the due timers before it looks for
calls again: a call that arrives meanwhile, a wait's included, waits for
the next round's head (lifecycle §7)."
  (if (plist-get facts :zygote)
      '(interrupts forks calls note)
    '(interrupts forks calls turns note)))

(defun romacs--isolate-wait-plan (facts)
  "What a worker does once its round is done, given FACTS, a plist:
:serving, :queued (calls noted), :forks (children asked of a zygote),
:zygote and :turned (its output and timers ran this round).  Wait, then
only note what arrived (the next round's head runs it), unless calls or
forks are already queued, or a worker ran no output this round (a child
forked in it, its round planned as its zygote's): then nothing."
  (and (plist-get facts :serving) (not (plist-get facts :queued))
       (not (and (plist-get facts :zygote) (plist-get facts :forks)))
       (or (plist-get facts :zygote) (plist-get facts :turned))
       '(wait note)))

(defun romacs--process-status-row (stage event bounded rest registered)
  "The effects on the process a status pass is at, at STAGE (`draining'
its output, in its `sentinel', or `between' processes), for EVENT:
`spent' (no filter call left: it stays changed, re-ticked, the pass
held) or `exit' (a callback left the pass), REST whether processes are
left it has not visited, REGISTERED whether the process is still in the
process list.  In a BOUNDED pass (a worker's loop, which serves on after
a quit) an exit keeps every status not yet notified pending: a process
still draining and registered is re-ticked, and with processes left the
global tick is raised for them; a process whose sentinel began, or one
a callback deleted, leaves nothing pending.  Unbounded (the master), an
exit does nothing, losing them (lifecycle §8)."
  (cond ((eq event 'spent) '((re-tick)))
        ((not bounded) nil)
        ((and (eq stage 'draining) registered) '((re-tick)))
        (rest '((raise)))))

(provide 'isolate-transition)
;;; isolate-transition.el ends here
