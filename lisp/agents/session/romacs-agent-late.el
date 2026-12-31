;;; romacs-agent-late.el --- What a run sends once another took its place  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A record can be read, or an event applied, once its session has another
;; run, or has ended.  It is folded into the shadow its run left then
;; (romacs-agent-lease.el): whether an exit cut a turn is asked of the run
;; that exited.  What the fold changed goes into the session, but for what is
;; the present run's, and the session's observers are told, each able to ask
;; whether the event is of a run gone by (`romacs-agent--late-p').

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-core)
(require 'romacs-agent-asks)
(require 'romacs-agent-manifest)
(require 'romacs-agent-journal)
(require 'romacs-agent-ends)
(require 'romacs-agent-lease)
(require 'romacs-agent-status)

;;; Whose an event is

(defun romacs-agent--verdict (mark now type)
  "How an event of TYPE, begun on at MARK, is applied: `live', `late' or nil.
MARK is as `romacs-agent--lease-mark' makes it and NOW the lease its session
has.  A run exits once, and a launch that fails again corrects its end."
  (pcase-let* ((`(,lease . ,ended) mark)
               (same (or (null lease) (romacs-agent--same-run-p lease now)))
               (since (and lease (romacs-agent-lease-ended (if same now lease)))))
    (cond ((and (eq type 'exit) (eq since 'exit) (not (eq ended 'exit))) nil)
          ((not same) 'late)
          ((or (null since) (eq since ended)) 'live)
          ((and (eq since 'unstarted) (not (eq type 'done))) 'live)
          (t 'late))))

(defvar romacs-agent--event-lease nil
  "While an event's observers run, its (EVENT LEASE HISTORICAL): the lease
its session had, and whether it is of a run before that one.")

(defun romacs-agent--late-p (session event)
  "Whether EVENT is of a run SESSION has no more.
Asked as each observer runs: one before it can have launched the next."
  (pcase romacs-agent--event-lease
    (`(,(pred (eq event)) ,lease ,historical)
     (or historical (not (romacs-agent--same-run-p lease (romacs-agent--lease session)))))))

(defun romacs-agent--own-type (session event)
  "EVENT's type, or nil when it is late: it says nothing of SESSION's run."
  (unless (romacs-agent--late-p session event) (plist-get event :type)))

;;; Telling observers

(defvar romacs-agent--deferred-state nil
  "While delivering a held or a late event, its (EVENT KEY LIVE) at the time
raised.")

(defun romacs-agent--event-live-p (session event)
  "Whether SESSION raised EVENT outside journal and supervisor replay."
  (if (eq event (car romacs-agent--deferred-state))
      (nth 2 romacs-agent--deferred-state)
    (and (not (eq session romacs-agent--journal-replay))
         (or (romacs-agent-caught-up session)
             (and (eq (plist-get event :type) 'unstarted) (not (romacs-agent--replaying-p session)))))))

(defun romacs-agent--transition-key (session)
  "Distinguish a retry showing the previous unseen failure from a new failure."
  (let ((key (romacs-agent-ui--state-key session)))
    (if (and (eq key 'failed) (memq (romacs-agent-state session) '(starting running)))
        'retrying
      key)))

(defun romacs-agent--event-state-key (session event)
  "Return SESSION's transition key at EVENT, or its current one for nil."
  (if (and event (eq event (car romacs-agent--deferred-state)))
      (cadr romacs-agent--deferred-state)
    (romacs-agent--transition-key session)))

(defun romacs-agent--tell (session event &optional historical lease)
  "Give EVENT to SESSION's observers, now or once an admission is over.
It was raised under LEASE, and a HISTORICAL one is of a run before that."
  (let ((lease (list event (or lease (romacs-agent--lease session)) historical))
        (state (when (or romacs-agent--held historical)
                 (list event (romacs-agent--transition-key session)
                       (and (not historical) (romacs-agent--event-live-p session event))))))
    (romacs-agent--observe
     (lambda ()
       (let ((romacs-agent--event-lease lease)
             (romacs-agent--deferred-state (or state romacs-agent--deferred-state)))
         (romacs-agent--run-hook 'romacs-agent-event-functions session event))))))

;;; What a late fold changes

(defun romacs-agent--late-received (live before after)
  "LIVE's messages with those AFTER received since BEFORE, newest first.
What LIVE received itself since is newer."
  (let* ((fresh (cl-remove-if (lambda (message) (memq message before)) after))
         (ids (mapcar (lambda (message) (plist-get message :id)) fresh))
         (kept (cl-remove-if (lambda (message) (member (plist-get message :id) ids)) live)))
    (append (cl-remove-if (lambda (message) (memq message before)) kept) fresh
            (cl-remove-if-not (lambda (message) (memq message before)) kept))))

(defun romacs-agent--late-brief (live sent)
  "LIVE, what the next prompt carries, without what SENT, its last run's,
has been given since.  That a turn was cut is the next run's to hear."
  (let ((warnings (cl-set-difference (plist-get live :warnings) (plist-get sent :warnings) :test #'equal)))
    (append (cl-loop for (key value) on live by #'cddr
                     unless (or (eq key :warnings)
                                (and (not (eq key :cut)) (equal value (plist-get sent key))))
                     append (list key value))
            (and warnings (list :warnings warnings)))))

(defun romacs-agent--late-count (live before after)
  "LIVE with what a fold added to BEFORE, AFTER, and no less than AFTER."
  (max (+ live (- after before)) after))

(defun romacs-agent--merge-late (live before after)
  "Put in LIVE, a session, what a late fold changed from BEFORE to AFTER.
Cursors only go on, counts add, and what LIVE has changed itself is its own.
How the fold's run ended is LIVE's last outcome only while no later end is."
  (cl-macrolet ((latest (field) `(setf (,field live) (max (or (,field live) 0) (or (,field after) 0))))
                (changed (field) `(when (and (not (equal (,field after) (,field before)))
                                             (equal (,field live) (,field before)))
                                    (setf (,field live) (,field after))
                                    t)))
    (latest romacs-agent-seq)
    (when (romacs-agent-input-seq after) (latest romacs-agent-input-seq))
    (latest romacs-agent-completed-seq)
    (when (romacs-agent-ended-at after) (latest romacs-agent-ended-at))
    (when (romacs-agent-last-time after) (latest romacs-agent-last-time))
    (cl-callf romacs-agent--late-count (romacs-agent-turns live) (romacs-agent-turns before) (romacs-agent-turns after))
    (cl-callf romacs-agent--late-count (romacs-agent-inputs live)
      (romacs-agent-inputs before) (romacs-agent-inputs after))
    (changed romacs-agent-cost)
    (changed romacs-agent-handover)
    (cl-callf romacs-agent--late-received (romacs-agent-received live)
      (romacs-agent-received before) (romacs-agent-received after))
    (when (and (romacs-agent-brief before) (null (romacs-agent-brief after)))
      (cl-callf romacs-agent--late-brief (romacs-agent-brief live) (romacs-agent-brief before)))
    (setf (romacs-agent-ends live)
          (romacs-agent--ends-merged (romacs-agent-ends live)
                                     (cl-set-difference (romacs-agent-ends after) (romacs-agent-ends before))))
    (changed romacs-agent-harness-session)))

(defun romacs-agent--merge-outcome (live after)
  "Make how AFTER's run ended LIVE's last outcome, when it is the later."
  (when (> (romacs-agent-done-seq after) (romacs-agent-done-seq live))
    (setf (romacs-agent-done-seq live) (romacs-agent-done-seq after)
          (romacs-agent-reply live) (romacs-agent-reply after)
          (romacs-agent-failed live) (romacs-agent-failed after))))

(defun romacs-agent--fold-late (session shadow fold)
  "Call FOLD, which changes SHADOW, and give SESSION what is its of that.
A request SESSION's run waits on too stays known to its parent."
  (let ((before (copy-romacs-agent shadow)) (forget romacs-agent--forget-ask-function))
    (prog1 (let ((romacs-agent--forget-ask-function
                  (and forget (lambda (_ id)
                                (unless (gethash id (romacs-agent-approvals session)) (funcall forget session id))))))
             (funcall fold))
      (when (romacs-agent--merge-late session before shadow)
        (romacs-agent--keep-harness-session session))
      (unless (romacs-agent-lease-ended (romacs-agent--lease session)) (romacs-agent--merge-outcome session shadow))
      (when-let* ((forked (plist-get (romacs-agent-options shadow) :forked))
                  ((not (eq forked (plist-get (romacs-agent-options before) :forked)))))
        (setf (romacs-agent-options session)
              (plist-put (copy-sequence (romacs-agent-options session)) :forked forked)))
      (romacs-agent--summary-stale (romacs-agent-id session)))))

(defun romacs-agent--late-told-p (session event)
  "Whether SESSION's observers hear the late EVENT.
Nobody is asked for a run that is gone, nor told that a request of its is
answered when one the present run waits on has its id."
  (pcase (plist-get event :type)
    ('approval nil)
    ('answered (not (gethash (plist-get event :request-id) (romacs-agent-approvals session))))
    (_ t)))

(provide 'romacs-agent-late)
;;; romacs-agent-late.el ends here
