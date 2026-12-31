;;; romacs-agent-catch-up.el --- What a run left that ended unattached  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; With no host to attach to, what became of a run is read from its files: the
;; records unseen, the status its host wrote last, and whether the host died in
;; the middle of a turn.  Each read can wait, and another turn attach or launch
;; the session in it, which ends the reading (`romacs-agent--keep-lease').

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-agent-ends)
(require 'romacs-agent-journal)
(require 'romacs-agent-lease)
(require 'romacs-agent-relay)
(require 'romacs-agent-state)

(defun romacs-agent--caught-up-p (session)
  "Replay SESSION's unseen records and return non-nil if its harness exited.
While awaiting a launch, require a new run and exit in the journal
or final status past the sequence seen at launch.
What the replay folded is kept, so the next start reads on from there.
Nil once another run or attachment took SESSION."
  (let ((lease (romacs-agent--lease session)) (ended nil))
    (catch 'replaced
      (setq ended (romacs-agent--fold-to-exit session lease))
      (romacs-agent--keep-lease session lease)
      (when ended (romacs-agent--finish-attachment session)))
    (and ended (romacs-agent--leased-p session lease))))

(defun romacs-agent--fold-to-exit (session lease)
  "Fold what SESSION, under LEASE, has not seen; non-nil if its run exited.
Within a `replaced' catch (`romacs-agent--keep-lease')."
  ;; Begun by this editor, it has read none: on from what it was sent.
  (unless (romacs-agent-journal-start session) (romacs-agent--read-on-from-seen session))
  (let* ((launching (gethash (romacs-agent-id session) romacs-agent--launched))
         ;; Its run's records follow, however many tries have read some since.
         (seen (if (integerp launching) launching (romacs-agent-seq session)))
         ;; With none seen, its whole journal, but only once its run ended.
         (start (or (romacs-agent-journal-start session)
                    (and (zerop (romacs-agent-seq session)) (romacs-agent--launch-ended-p session) 0)))
         (ran (not launching)) (ended nil))
    (romacs-agent--keep-lease session lease)
    (when start
      (romacs-agent--read-journal
       session (lambda (record)
                 (romacs-agent--keep-lease session lease)
                 (cond ((and launching (romacs-agent--note-p record "run") (romacs-agent--begins-p session record seen))
                        (setq ran t ended nil))
                       ((and ran (not (eq (gethash "exit" record :absent) :absent)))
                        (setq ended t)))
                 (romacs-agent--record-from-disk session record))
       start)
      (romacs-agent--keep-lease session lease)
      (or (romacs-agent--fold-exit-status session lease ended (and launching seen)) ended))))

(defun romacs-agent--fold-exit-status (session lease ended launched)
  "Apply the status SESSION's host left, when it exited; non-nil if so.
Its journal is read, its exit there if ENDED.  LAUNCHED is the seq the run
awaited comes after, or nil.  LEASE as `romacs-agent--fold-to-exit'."
  (let ((partial (eq (gethash session romacs-agent--ends-partial) 'attaching)))
    (when-let* ((status (and (or partial (not ended)) (romacs-agent--read-status session)))
                ((progn (romacs-agent--keep-lease session lease) (romacs-agent--status-own-p session status)))
                ((romacs-agent--exited-after-p status launched)))
      (when (and partial (romacs-agent--result-ahead session status)) (romacs-agent--fold-unseen session))
      (romacs-agent--keep-lease session lease)
      (unless (and launched (romacs-agent--fold-launch-exit session status launched))
        (romacs-agent--keep-lease session lease)
        (when launched (romacs-agent--lease-acknowledged session nil))
        (romacs-agent--apply-status session status partial)
        (romacs-agent--keep-lease session lease)
        (romacs-agent--say-ended session))
      t)))

(defun romacs-agent--cut-turn (session)
  "Where the turn SESSION's last supervisor left under way began, its
seq, or nil: as it last said (`status.json'), else by its records.  An
end the session has already, its harness's exit too, is that turn's."
  (let* ((status (romacs-agent--read-status session))
         (turn (if status (gethash "turnSeq" status) (romacs-agent-input-seq session)))
         (done (and status (gethash "doneSeq" status))))
    (and (integerp turn)
         (> turn (max (romacs-agent-done-seq session) (if (integerp done) done 0)))
         (not (and status (member (gethash "state" status) '("exited" "unstarted"))))
         turn)))

(defun romacs-agent--end-dead-run (session)
  "End SESSION's run when its supervisor died in the middle of a turn
\(`romacs-agent--host-dead-p'), as the harness's exit it could not record
would (`romacs-agent--apply-exit-event'); non-nil when it did.  One that
died with no turn under way ends nothing, nor does one stopped here or
giving way to the next."
  (when-let* ((lease (romacs-agent--lease session))
              ((not (or (process-live-p (romacs-agent-connection session)) (romacs-agent-cancelled session)
                        (romacs-agent-stopped session) (eq (romacs-agent-state session) 'starting)
                        (eq (plist-get (romacs-agent-pending-selection session) :state) 'restarting)
                        (gethash session romacs-agent--relaunching)
                        (gethash (romacs-agent-id session) romacs-agent--launched))))
              (turn (romacs-agent--cut-turn session))
              ((romacs-agent--host-dead-p session))
              ;; Owed before its socket goes, which a restart looks for.
              ((progn (when (plist-get (romacs-agent-options session) :parent)
                        (romacs-agent-mark (romacs-agent-id session) 'owed t))
                      (not (romacs-agent--supervisor-listens-p session))))
              (status (or (romacs-agent--read-status session) t))
              ((romacs-agent--leased-p session lease)))
    (romacs-agent--apply-status session status)
    (when (romacs-agent--leased-p session lease)
      (setf (romacs-agent-input-seq session) (max turn (or (romacs-agent-input-seq session) 0)))
      (romacs-agent--raise session (list :type 'exit :seq (1+ (romacs-agent-seq session)) :time (float-time)
                                         :status "its supervisor died"))
      (when (romacs-agent--leased-p session lease) (romacs-agent--changed session))
      t)))

(provide 'romacs-agent-catch-up)
;;; romacs-agent-catch-up.el ends here
