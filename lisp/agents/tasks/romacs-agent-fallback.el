;;; romacs-agent-fallback.el --- Going on past a cybersecurity filter -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A provider's cybersecurity filter can stop a turn of ordinary work.
;; Its driver says so (a `done' event's :failure `cyber').  The session
;; then goes on under the next harness of `romacs-agent-cyber-fallbacks',
;; as a switch by hand does: the same task, a new conversation briefed on
;; the old.  Asking the same model again mostly stops at the filter again,
;; and the prompt is never reworded to pass it.
;;
;; The parent of a delegated task is told of the switch, and of one its
;; harness made itself (a `status' event's :switched).  With nowhere to
;; go on, the stopped turn's end reaches it as any failure does.

;;; Code:
(require 'romacs-agent-late)
(require 'cl-lib)
(require 'romacs-agent-room)
(require 'romacs-agent-selection)
(require 'romacs-agent-renew)
(require 'romacs-agent-ends)
(require 'romacs-agent-wake)

(defcustom romacs-agent-cyber-fallbacks '((agy . "gemini-4-neon") (claude . "claude-opus-5-6"))
  "Where a session goes on when a cybersecurity filter stops its turn.
Each is (PROVIDER . MODEL), tried in order: PROVIDER a harness's symbol,
for the first account of its pool with room, or an instance's name; MODEL
nil for its default.  Those of the session's own harness are passed over.
A turn that goes on this way and is stopped again tries only the ones
after its own.  Nil: the session stays, its turn failed."
  :type '(repeat (cons (choice (symbol :tag "Harness") (string :tag "Instance"))
                       (choice (const :tag "Its default" nil) (string :tag "Model"))))
  :group 'romacs-agent)

(defun romacs-agent-fallback--rest (chain harness again)
  "The entries of CHAIN, each (HARNESS PROVIDER . MODEL), to try from HARNESS.
AGAIN: its turn was itself a fallback's, so only those after its own."
  (cl-remove harness (if again (cdr (cl-member harness chain :key #'car)) chain) :key #'car))

(defun romacs-agent-fallback--instance (provider model)
  "The enabled instance PROVIDER names that has room for MODEL, or nil."
  (when-let* ((instance (if (symbolp provider) (romacs-agent-pool-pick provider nil model)
                          (romacs-agent--configured provider)))
              ((plist-get instance :enabled))
              ((romacs-agent-room (plist-get instance :name))))
    instance))

(defun romacs-agent-fallback--target (session)
  "Where SESSION goes on from its stopped turn, (INSTANCE . MODEL), or nil."
  (let ((chain (cl-loop for (provider . model) in romacs-agent-cyber-fallbacks
                        for harness = (if (symbolp provider) provider
                                        (plist-get (romacs-agent--configured provider) :harness))
                        when harness collect (cl-list* harness provider model))))
    (cl-loop for (_ provider . model) in (romacs-agent-fallback--rest
                                          chain (romacs-agent-harness session)
                                          (equal (romacs-agent-own-turn session) romacs-agent--fallback-continue))
             for instance = (romacs-agent-fallback--instance provider model)
             when instance return (cons instance model))))

(defun romacs-agent-fallback--tell (session state text)
  "Tell the parent of SESSION TEXT, its STATE, unless none of its ends wake it."
  (when-let* ((id (plist-get (romacs-agent-options session) :parent))
              ((not (equal (romacs-agent-tools--wake-rule session) "none")))
              (parent (romacs-agent-load-session id))
              ((romacs-agent--goes-on-p parent)))
    (romacs-agent-tools--deliver parent (romacs-agent-tools--notice session state text) #'ignore nil nil 'next)))

;; A task that goes on is not failed: its stopped turn's end stays owed to
;; its parent, unreported (`romacs-agent--partial-ends-p'), until a turn
;; begins under the new harness.  Whatever stops that gives the end back.

(defun romacs-agent-fallback--wait (session entry)
  "Hold SESSION's stopped turn from its parent as ENTRY says
\(`romacs-agent--going-on'), anew for a while: past the launch's own
`romacs-agent-start-deadline', which says more of why it did not start."
  (when-let* ((timer (plist-get entry :timer))) (cancel-timer timer))
  (puthash session (plist-put entry :timer (run-at-time (* 1.25 romacs-agent-start-deadline) nil #'romacs-agent-fallback--failed
                                                        session "it did not start in time"))
           romacs-agent--going-on))

(defun romacs-agent-fallback--released (session)
  "Hold SESSION's stopped turn no longer; return what held it, or nil."
  (when-let* ((entry (gethash session romacs-agent--going-on)))
    (cancel-timer (plist-get entry :timer))
    (remhash session romacs-agent--going-on)
    (romacs-agent--summary-stale (romacs-agent-id session))
    entry))

(defun romacs-agent-fallback--given-up (session)
  "SESSION does not go on: its parent has its stopped turn's end, or the
newer one that its new harness, gone before a turn, left in its place."
  (when-let* ((entry (romacs-agent-fallback--released session)))
    (dolist (item (cl-remove romacs-agent--fallback-continue (romacs-agent-queue session)
                             :key #'romacs-agent-item-own :test-not #'equal))
      (romacs-agent--dequeue session item))
    (when (plist-get (romacs-agent-options session) :parent)
      (when (> (or (caar (romacs-agent-ends session)) 0) (plist-get entry :seq))
        (romacs-agent-tools--answer session (plist-get entry :seq)))
      (romacs-agent-tools--wake session))
    (romacs-agent--changed session)))

(defun romacs-agent-fallback--failed (session why)
  "SESSION's switch from its stopped turn failed for WHY.  Its parent, told
so, may give the work to another: a late start does not go on with it."
  (when (gethash session romacs-agent--going-on)
    (setf (romacs-agent-driver-state session) (plist-put (romacs-agent-driver-state session) :renew-continuation nil))
    (romacs-agent-fallback--given-up session)
    (romacs-agent--raise session (list :type 'error :text (format "Not switched to another model: %s" why)))))

(defun romacs-agent-fallback--taken (session)
  "A turn of SESSION began under the harness it goes on with: its parent is
told, in place of the ends held till then."
  (when-let* ((entry (romacs-agent-fallback--released session))
              ((plist-get (romacs-agent-options session) :parent)))
    ;; The stopped turn's even while a load still reads the ends back, and
    ;; none before it: a result still on its way goes on.
    (let ((first (plist-get entry :first)))
      (dolist (seq (cl-adjoin first (mapcar #'car (romacs-agent-tools--unhanded session))))
        (when (and (<= first seq) (< seq (romacs-agent-input-seq session)))
          (romacs-agent-tools--answer session seq))))
    (romacs-agent-fallback--tell
     session "model switched"
     (format "A cybersecurity filter stopped its turn%s. The same task goes on with %s, in a new conversation \
briefed on this one. Its result comes as usual: do not delegate it again."
             (if-let* ((from (plist-get entry :from))) (concat " with " from) "")
             (romacs-agent-fallback--name (romacs-agent-model session) (romacs-agent-provider session))))))

(defun romacs-agent-fallback--name (model provider)
  (format "%s on %s" (or model "the default model") provider))

(defun romacs-agent-fallback--go-on (session instance model)
  "Switch SESSION, its turn just stopped, to INSTANCE on MODEL."
  (let* ((from (romacs-agent-fallback--name (romacs-agent-model session) (romacs-agent-provider session)))
         (to (romacs-agent-fallback--name model (plist-get instance :name)))
         (seq (romacs-agent-done-seq session))
         (item (romacs-agent-item (format "A cybersecurity filter stopped the last turn, run with %s. You now run with %s. \
Go on with the work from where it stopped." from to)
                                  :kind 'next :own romacs-agent--fallback-continue :id (format "%s-%d" romacs-agent--fallback-continue seq))))
    (romacs-agent-switch-harness
     session (plist-get instance :name) model nil item
     (lambda (outcome)
       (if (eq (car outcome) :error) (romacs-agent-fallback--failed session (cadr outcome))
         (when-let* ((entry (gethash session romacs-agent--going-on))) (romacs-agent-fallback--wait session entry)))))
    (romacs-agent-fallback--wait session (list :first seq :seq seq :from from :item item))
    (romacs-agent--raise session (list :type 'status :text (format "Stopped by a cybersecurity filter: going on with %s" to)))))

(defun romacs-agent-fallback--journaled (session entry)
  "SESSION's switch is journaled: its continuation, in ENTRY, goes ahead of
what waits, and a restart finds it (`romacs-agent-fallback--loaded').
A turn the old harness took by itself meanwhile is behind it."
  (when-let* ((item (plist-get entry :item)))
    (plist-put (plist-put entry :item nil) :seq (romacs-agent-done-seq session))
    (romacs-agent--enqueue-first session item)))

(defun romacs-agent-fallback--loaded (session _manifest)
  "SESSION, loaded with its continuation still to go, a restart having cut
its switch: its stopped turn is held as it was."
  (when-let* (((not (gethash session romacs-agent--going-on)))
              ((romacs-agent--limit-allowed-p session))
              (item (cl-find romacs-agent--fallback-continue (romacs-agent-queue session)
                             :key #'romacs-agent-item-own :test #'equal)))
    ;; Its id names the turn it goes on from.
    (romacs-agent-fallback--wait
     session (list :first (string-to-number (string-remove-prefix (concat romacs-agent--fallback-continue "-")
                                                                  (romacs-agent-item-id item)))
                   :seq (romacs-agent-done-seq session)))))

;; Its queue is restored first (`romacs-agent--restore-queue').
(add-hook 'romacs-agent-loaded-functions #'romacs-agent-fallback--loaded 10)

(defun romacs-agent-fallback--follow (session entry event)
  "SESSION goes on as ENTRY says: EVENT may begin its turn, or stop that."
  (cond ((not (romacs-agent--limit-allowed-p session)) (romacs-agent-fallback--given-up session))
        ((eq (plist-get event :type) 'renewed) (romacs-agent-fallback--journaled session entry))
        ((plist-get entry :item) nil)
        ((> (or (romacs-agent-input-seq session) 0) (plist-get entry :seq))
         (romacs-agent-fallback--taken session))
        ;; Its new run never started, or ended with no turn begun.
        ((or (eq (plist-get event :type) 'unstarted) (> (romacs-agent-done-seq session) (plist-get entry :seq)))
         (romacs-agent-fallback--given-up session))))

(defun romacs-agent-fallback--stopped (session)
  "SESSION's live turn was stopped by a cybersecurity filter: go on elsewhere.
A switch or renewal asked for already decides instead."
  (when-let* (((romacs-agent--limit-allowed-p session))
              ((not (or (romacs-agent--held-p session) (romacs-agent-pending-selection session)
                        (romacs-agent-renew-pending-switch session))))
              (target (romacs-agent-fallback--target session)))
    (condition-case err (romacs-agent-fallback--go-on session (car target) (cdr target))
      (user-error (romacs-agent--raise session (list :type 'error :text (error-message-string err)))))))

(defvar romacs-agent-fallback--told (make-hash-table :test #'eq :weakness 'key)
  "A session to the last (FROM . TO) switch of its harness's its parent was
told: a harness can switch anew each turn.")

(defun romacs-agent-fallback--on-event (session event)
  "Go on from a stopped turn of SESSION, or tell of a switch, as EVENT says."
  (when-let* (((not (romacs-agent--late-p session event)))
              (entry (gethash session romacs-agent--going-on)))
    (romacs-agent-fallback--follow session entry event))
  (pcase (romacs-agent--own-type session event)
    ('done (when (and (eq (plist-get event :failure) 'cyber) (romacs-agent--live-p session))
             (romacs-agent-fallback--stopped session)))
    ('status (when-let* ((switched (plist-get event :switched))
                         ((romacs-agent--live-p session))
                         ((not (equal switched (gethash session romacs-agent-fallback--told)))))
               (puthash session switched romacs-agent-fallback--told)
               (romacs-agent-fallback--tell session "model switched" (plist-get event :text))))))

;; Before a full context renews at the same end (`romacs-agent-renew--at-end').
(add-hook 'romacs-agent-event-functions #'romacs-agent-fallback--on-event -10)

(provide 'romacs-agent-fallback)
;;; romacs-agent-fallback.el ends here
