;;; romacs-agent-lease.el --- Whose a session's run and attachment are  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session is launched, attached and folded in steps that wait, and another
;; turn can launch or attach it in each wait.  Two questions tell what a step
;; may still do.  Is its work the session's?  It holds the lease the session
;; has, by `eq'.  Whose is a record or a status?  The run its host names by
;; the id this editor gave it at launch, by `equal'.
;;
;; A launch or an attachment takes a new lease.  The one it replaces keeps a
;; shadow, the session as it stood, by which what its run sent late is still
;; judged (romacs-agent-late.el).  Until the launched run's own first record,
;; what is read is the run's before it, folded into the predecessor's shadow.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-rpc)
(require 'romacs-agent-record)

(cl-defstruct (romacs-agent-lease (:constructor romacs-agent--lease-make) (:copier nil))
  "What one launch or attachment of a session holds.
HOST-RUN is the id its host was given, or nil when none is known.  PHASE is
`checking' during before-launch checks, `preparing' until its host is started,
`awaited' until its first record,
then `begun', or `failed'; nil when the run was found, not launched here.
ENDED says how the run ended (`exit' or `unstarted'), END-SEQ where a failed
launch's end was noted.  SHADOW is the session as this lease left it, and
PREDECESSOR as the last run that began before this one did.  A shadow has no
lease, so none keeps another."
  host-run phase ended end-seq shadow predecessor)

(defvar romacs-agent--leases (make-hash-table :test #'eq :weakness 'key)
  "Each session to the lease it has now.  Kept beside the session record, so
a copy of one holds none.")

(defun romacs-agent--lease (session)
  "The lease SESSION has now, made when first asked for; nil for a copy."
  (unless (romacs-agent--replay-copy-p session)
    (or (gethash session romacs-agent--leases)
        (puthash session (romacs-agent--lease-make) romacs-agent--leases))))

(defun romacs-agent--leased-p (session lease)
  "Whether SESSION still has LEASE: no launch or attachment came since."
  (eq lease (romacs-agent--lease session)))

(defun romacs-agent--keep-lease (session lease)
  "Go on while SESSION has LEASE, else leave by the `replaced' catch.
Its value is then the attachment SESSION has got meanwhile, or nil."
  (unless (romacs-agent--leased-p session lease)
    (let ((connection (romacs-agent-connection session)))
      (throw 'replaced (and (process-live-p connection) connection)))))

(defun romacs-agent--lease-mark (session &optional lease)
  "LEASE, or the one SESSION has, and how its run had ended by now."
  (let ((lease (or lease (romacs-agent--lease session))))
    (cons lease (and lease (romacs-agent-lease-ended lease)))))

(defun romacs-agent--same-run-p (lease other)
  "Whether LEASE and OTHER are of one run: a reconnection goes on with it."
  (or (eq lease other)
      (and lease other (romacs-agent-lease-host-run lease)
           (equal (romacs-agent-lease-host-run lease) (romacs-agent-lease-host-run other)))))

(defun romacs-agent--preparing-p (session)
  "Whether SESSION's next run is still to be started: there is no host yet."
  (when-let* ((lease (romacs-agent--lease session))) (memq (romacs-agent-lease-phase lease) '(checking preparing))))

(defun romacs-agent--checking-p (session)
  "Whether SESSION has yet to finish its before-launch checks."
  (when-let* ((lease (romacs-agent--lease session))) (eq (romacs-agent-lease-phase lease) 'checking)))

(defun romacs-agent--awaited-run (session)
  "The id of the run SESSION launched and has read nothing of, or nil."
  (when-let* ((lease (romacs-agent--lease session))
              ((eq (romacs-agent-lease-phase lease) 'awaited))
              ((not (romacs-agent-lease-ended lease))))
    (romacs-agent-lease-host-run lease)))

(defun romacs-agent--minted-run (host-run)
  "HOST-RUN when an editor gave it, else nil: an older host names its own."
  (and (stringp host-run) (string-prefix-p "run-" host-run) host-run))

(defun romacs-agent--host-awaited-p (session host-run)
  "Whether a host that names its run HOST-RUN can be the one SESSION awaits.
Any is when SESSION awaits none, or when HOST-RUN is an older host's."
  (or (null (romacs-agent--awaited-run session))
      (romacs-agent--names-run-p (romacs-agent--lease session) host-run)))

;;; Shadows

(defun romacs-agent--snapshot (session)
  "SESSION as it stands, to fold more of its run into and change nothing of it.
It keeps its cursors, unlike a scratch copy, and nothing that sends, waits
or draws."
  (let ((shadow (copy-romacs-agent session)))
    (setf (romacs-agent-driver-state shadow) (copy-sequence (romacs-agent-driver-state session))
          (romacs-agent-approvals shadow) (copy-hash-table (romacs-agent-approvals session))
          (romacs-agent-streamed shadow) (copy-hash-table (romacs-agent-streamed session))
          (romacs-agent-tools shadow) (copy-hash-table (romacs-agent-tools session))
          (romacs-agent-queue shadow) nil (romacs-agent-queue-tail shadow) nil
          (romacs-agent-queue-length shadow) 0 (romacs-agent-dispatch shadow) nil
          (romacs-agent-connection shadow) nil (romacs-agent-unit shadow) nil (romacs-agent-buffer shadow) nil
          (romacs-agent-pending-selection shadow) nil (romacs-agent-startup-pending shadow) nil
          (romacs-agent-models-request shadow) nil (romacs-agent-subagents shadow) nil)
    (romacs-agent--mark-copy shadow)))

(defun romacs-agent--shadow (session lease)
  "LEASE's shadow, taken of SESSION now unless it has one."
  (or (romacs-agent-lease-shadow lease)
      (setf (romacs-agent-lease-shadow lease) (romacs-agent--snapshot session))))

(defun romacs-agent--lease-ends (session how)
  "SESSION's run is about to end HOW, `exit' or `unstarted'.
Its shadow is taken first: an exit clears what a late record is judged by."
  (when-let* ((lease (romacs-agent--lease session)))
    (romacs-agent--shadow session lease)
    (setf (romacs-agent-lease-ended lease) how)))

;;; Launching

(defun romacs-agent--lease-before (session lease)
  "The shadow of the last run that began before SESSION's next, LEASE its last.
One launched and never heard of can have left records unread: with none begun
before it, they are its own.  Nil when none was launched before."
  (let ((unheard (not (or (eq (romacs-agent-lease-phase lease) 'begun)
                          (plist-get (romacs-agent-driver-state session) :run))))
        (before (romacs-agent-lease-predecessor lease)))
    ;; Records alone tell of no run: a note can be written before the first.
    (cond ((and unheard (or before (null (romacs-agent-lease-phase lease)))) before)
          ;; Its shadow is from before its end, which is told once.
          ((romacs-agent-lease-ended lease) (romacs-agent--snapshot session))
          (t (romacs-agent--shadow session lease)))))

(defun romacs-agent--begin-run (session launch)
  "Call LAUNCH, which launches SESSION's next run, that run's lease taken.
Everything of the run before it is still as it was then.  Left by an error
or a quit before anything was told, the lease before it stands again."
  (let* ((last (romacs-agent--lease session)) (done nil)
         (before (romacs-agent--lease-before session last))
         (lease (romacs-agent--lease-make :host-run (concat "run-" (romacs-agent--uuid)) :phase 'preparing
                                          :predecessor before)))
    (romacs-agent--shadow session last)
    (puthash session lease romacs-agent--leases)
    (unwind-protect (prog1 (funcall launch)
                      (setq done t)
                      ;; One launched meanwhile awaits its own host.
                      (when (romacs-agent--leased-p session lease) (romacs-agent--run-launched session)))
      (when (and (not done) (romacs-agent--leased-p session lease) (eq (romacs-agent-lease-phase lease) 'preparing))
        (if (romacs-agent-lease-ended lease) (setf (romacs-agent-lease-phase lease) 'failed)
          (unless (romacs-agent-lease-ended last) (setf (romacs-agent-lease-shadow last) nil))
          (puthash session last romacs-agent--leases))))))

(defun romacs-agent--run-launched (session &optional started)
  "SESSION's next run has its host: its records are awaited.
STARTED says the host was seen to start: a stop come meanwhile has it to end."
  (let ((lease (romacs-agent--lease session)))
    (when (or (eq (romacs-agent-lease-phase lease) 'preparing)
              (and started (eq (romacs-agent-lease-phase lease) 'failed)))
      (setf (romacs-agent-lease-phase lease) 'awaited))))

(defun romacs-agent--void-run (session)
  "SESSION is stopped: a run still prepared is not started."
  (when (romacs-agent--preparing-p session)
    (setf (romacs-agent-lease-phase (romacs-agent--lease session)) 'failed)))

(defun romacs-agent--check-launch (session lease)
  "Signal unless SESSION's launch under LEASE may go on."
  (unless (romacs-agent--leased-p session lease)
    (error "Session %s was launched again meanwhile" (romacs-agent-title session)))
  (when (eq (romacs-agent-lease-phase lease) 'checking)
    (error "Session %s is still checking before launch" (romacs-agent-title session)))
  (when (eq (romacs-agent-lease-phase lease) 'failed)
    (error "Session %s was stopped before it started" (romacs-agent-title session))))

;;; Attaching

(defun romacs-agent--lease-attached (session)
  "SESSION is attached anew: the lease of that attachment, on the same run."
  (let ((last (romacs-agent--lease session)))
    (romacs-agent--shadow session last)
    (puthash session (romacs-agent--lease-make :host-run (romacs-agent-lease-host-run last)
                                               :phase (romacs-agent-lease-phase last)
                                               :predecessor (romacs-agent-lease-predecessor last))
             romacs-agent--leases)))

(defun romacs-agent--lease-begun (session &optional host-run)
  "SESSION's run has begun, HOST-RUN when its note names it.
A run found here, not launched, is known by that name from now."
  (when-let* ((lease (romacs-agent--lease session))
              ((romacs-agent--host-awaited-p session host-run)))
    (unless (romacs-agent--awaited-run session)
      (setf (romacs-agent-lease-host-run lease) (romacs-agent--minted-run host-run)))
    (setf (romacs-agent-lease-phase lease) 'begun (romacs-agent-lease-ended lease) nil
          (romacs-agent-lease-end-seq lease) nil
          (romacs-agent-lease-shadow lease) nil (romacs-agent-lease-predecessor lease) nil)))

(defun romacs-agent--names-run-p (lease host-run)
  "Whether HOST-RUN, as a host names its run, can be LEASE's.
It is when either is not known: an older host's name says nothing."
  (let ((run (romacs-agent-lease-host-run lease)) (named (romacs-agent--minted-run host-run)))
    (or (null run) (null named) (equal run named))))

(defun romacs-agent--lease-acknowledged (session host-run)
  "SESSION's host, of the run HOST-RUN, has sent all it had: its run began."
  (let ((lease (romacs-agent--lease session)))
    ;; It can be of a run another editor launched since.
    (if (not (and (eq (romacs-agent-lease-phase lease) 'begun) (romacs-agent--names-run-p lease host-run)))
        (romacs-agent--lease-begun session host-run)
      (unless (romacs-agent-lease-host-run lease)
        (setf (romacs-agent-lease-host-run lease) (romacs-agent--minted-run host-run))))))

;;; Whose a record is

(defun romacs-agent--status-own-p (session status)
  "Whether STATUS, a host's, can be of the run SESSION's lease names."
  (romacs-agent--names-run-p (romacs-agent--lease session) (gethash "hostRun" status)))

(defun romacs-agent--begins-p (session record floor)
  "Whether RECORD, a run's note, is of the run SESSION launched.
One that names no run is when it comes after FLOOR, the last seq as it was
launched, or when none is known.  With a launch that failed, a host that
sends its records runs one another editor launched.  One that names the
run launched is its own even before that launch has returned."
  (let* ((run (gethash "hostRun" (gethash "note" record))) (lease (romacs-agent--lease session))
         (own (and (romacs-agent--minted-run run) (equal run (romacs-agent-lease-host-run lease)))))
    (pcase (romacs-agent-lease-phase lease)
      ('awaited (if (romacs-agent--minted-run run) (romacs-agent--host-awaited-p session run)
                  (or (not (integerp floor)) (> (or (gethash "seq" record) 0) floor))))
      ('failed (or own (not (eq session romacs-agent--journal-replay))))
      ('checking nil)
      ('preparing own)
      (_ (> (or (gethash "seq" record) 0) (if (integerp floor) floor 0))))))

(defun romacs-agent--before-run (session record floor)
  "The shadow of the run before SESSION's launched one, when RECORD is its.
A note but of a run or a stop is the session's own, whichever run was on.
A run this editor knew nothing of (one before it started) is known by its
note: a shadow is taken for it then.  FLOOR as `romacs-agent--begins-p'."
  (when-let* ((lease (romacs-agent--lease session)))
    (let ((run (romacs-agent--note-p record "run")))
      (and (cond (run (not (romacs-agent--begins-p session record floor)))
                 ((romacs-agent--note-p record "stopped") t)
                 (t (not (hash-table-p (gethash "note" record)))))
           (or (romacs-agent-lease-predecessor lease)
               (and run (memq (romacs-agent-lease-phase lease) '(checking preparing awaited))
                    (setf (romacs-agent-lease-predecessor lease) (romacs-agent--snapshot session))))))))

(provide 'romacs-agent-lease)
;;; romacs-agent-lease.el ends here
