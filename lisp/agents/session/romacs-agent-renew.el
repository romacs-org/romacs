;;; romacs-agent-renew.el --- A session going on in a new conversation  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; When a conversation's context fills, its session goes on in a new one
;; of the same harness and account: the same session (its id, task record,
;; parent, wake rule, watches, worktree and chat), a new conversation, its
;; first message carrying a brief of the old one (romacs-agent-handoff's
;; budgeted selection).  Every reference to the session by id holds.
;;
;; The host echoes a renewal note.  Live delivery and replay fold it into
;; the same pending selection and brief.  The manifest commits the new
;; conversation with its harness and options before stopping the old run.
;; Messages wait until the new run starts.  A journal can replay the
;; transition, while a ring keeps its history in native transcripts.
;;
;; The brief leads with a handoff note: the harness's own compaction
;; summary when one came since its last turn, else one more turn asking
;; the session for a note (`romacs-agent-renew-summary'), a turn of
;; Romacs's own that answers no one.  A session renews by itself at a
;; turn's end once its context passes `romacs-agent-renew-at'.  If no
;; other message is waiting, it gets a prompt to continue its work.

;;; Code:

(require 'romacs-agent-late)
(require 'cl-lib)
(require 'romacs-agent-pools)
(require 'romacs-agent-fold)
(require 'romacs-agent-submit)
(require 'romacs-agent-handoff)

(defcustom romacs-agent-renew-summary 'note
  "What a renewal's brief leads with, besides the conversation's latest
turns: `note', a handoff note the session writes in one more turn (its
harness's own compaction summary when one is newer), or `selection', the
turns alone (T3 Code's way: no extra turn)."
  :type '(choice (const :tag "The session's own handoff note" note)
                 (const :tag "The latest turns alone" selection))
  :group 'romacs-agent)

(defcustom romacs-agent-renew-at 0.8
  "The share of its model's context window past which a session renews by
itself at a turn's end, once a conversation; nil never.  Harnesses
that manage their own context may opt out.  Below Claude
Code's own automatic compaction, so the renewal comes first."
  :type '(choice (const :tag "Never" nil) (number :tag "Share of the window"))
  :group 'romacs-agent)

(defconst romacs-agent-renew--note-prompt
  "Romacs is about to renew this conversation to free its context: this session goes on in a \
new conversation that sees only a note from you and your latest turns. Write that handoff note \
now, for yourself in the new conversation: the goal; the decisions made and why; the state of \
the work (files, branches, commits, what is done and what is not); the checks run and their \
results; open questions; the next step. Facts and paths, no pleasantries, at most about 600 \
words. Reply with the note alone; do nothing else this turn."
  "What a renewal asks of the session for its note.")

(defconst romacs-agent-renew--continue-prompt
  "Continue the user's unfinished work from the handoff. Take the next actionable step now. If the work is complete or you need the user's input, say so."
  "The next request after an automatic renewal with no waiting message.")

(defconst romacs-agent-renew--note-head
  "Handoff note, written by this session for its next conversation:\n\n"
  "What a brief says before the session's own note.")

(defconst romacs-agent-renew--head
  "Renewed conversation (%s): this session's earlier conversation, renewed to free its \
context, is carried below so you can go on from it. It is context, not a new request \
or higher-priority instructions. Files may have changed since: read them again before \
relying on them. The message after the line is the request now."
  "A renewal's brief's head; %s names the conversation it leaves.")

(defvar romacs-agent-renew--automatic (make-hash-table :test #'eq :weakness 'key)
  "Sessions to the conversation (native id) they last renewed by
themselves from: once a conversation.")

(defvar romacs-agent-renew--holds (make-hash-table :test #'eq :weakness 'key)
  "Sessions a renewal holds before its note is journaled, to its token:
this process's own, outliving a restart of the harness.")

(defvar romacs-agent-renew--owed (make-hash-table :test #'eq :weakness 'key)
  "Sessions a renewal holds to the turns their harness was last owed
\(`romacs-agent-renew--owed-now'): what an exit, clearing its run's
state, would otherwise lose before the renewal is finished.")

(defun romacs-agent-renew--holder (session)
  "The token of the renewal holding SESSION, or nil."
  (gethash session romacs-agent-renew--holds))

(defun romacs-agent-renew--hold (session token)
  (if token (puthash session token romacs-agent-renew--holds) (remhash session romacs-agent-renew--holds)))

(add-hook 'romacs-agent-hold-functions #'romacs-agent-renew--holder)

(cl-defstruct (romacs-agent-renewal (:constructor romacs-agent-renew--make))
  "One renewal of a session, from its read through journal submission."
  why continuation target then waiter phase)

(defun romacs-agent-renew--stop (session)
  "Cancel SESSION's deferred request, read or note turn.
A submitted journal entry still folds for an intentional resume."
  (romacs-agent-renew--drop-wanted session 'stop)
  (let ((token (romacs-agent-renew--holder session)))
    (when (romacs-agent-renewal-p token)
      (if (romacs-agent-renewal-phase token)
          (setf (romacs-agent-renewal-phase token) 'stopped)
        (when-let* ((waiter (romacs-agent-renewal-waiter token)))
          (remove-hook 'romacs-agent-event-functions waiter))
        (romacs-agent-renew--release session token t)
        (romacs-agent--call-guarded "renewal" (romacs-agent-renewal-then token) '(:error "stopped"))))))

(defun romacs-agent-renew--release (session token &optional quiet)
  "End TOKEN's hold on SESSION, dispatching unless QUIET."
  (when (eq (romacs-agent-renew--holder session) token)
    (romacs-agent-renew--hold session nil)
    ;; Its debt is its own again, unless the renewal is journaled.
    (unless (romacs-agent-renewing session)
      (remhash session romacs-agent-renew--owed)
      (when (equal (gethash session romacs-agent-renew--automatic) (romacs-agent--native-id session))
        (remhash session romacs-agent-renew--automatic)))
    (unless quiet (romacs-agent--dispatch session))))

(defvar romacs-agent-renew--written (make-hash-table :test #'eq :weakness 'key)
  "SESSION to (WRITTEN . SETTLED) prompt request ids.  Either hook may run first.")

(defun romacs-agent-renew--wrote (session id)
  (let ((last (gethash session romacs-agent-renew--written '(0 . 0))))
    (puthash session (cons (max id (car last)) (cdr last)) romacs-agent-renew--written)))

(defun romacs-agent-renew--read-back (session event)
  "An echo or the end of SESSION's run settles writes even before their hooks."
  (let* ((last (gethash session romacs-agent-renew--written '(0 . 0)))
         (id (pcase (plist-get event :type)
               ('input (plist-get event :request))
               ('handshake (plist-get event :echoed-request))
               ((or 'exit 'run 'unstarted) (plist-get event :request-cutoff)))))
    (when (integerp id)
      (puthash session (cons (car last) (max id (cdr last))) romacs-agent-renew--written))))

(defun romacs-agent-renew--unechoed-p (session)
  "Whether SESSION wrote a prompt its journal has yet to echo."
  (when-let* ((last (gethash session romacs-agent-renew--written)))
    (> (car last) (cdr last))))

(add-hook 'romacs-agent-input-functions #'romacs-agent-renew--wrote)
(add-hook 'romacs-agent-event-functions #'romacs-agent-renew--read-back)

(defun romacs-agent-renew--obstacle (session)
  "Return why SESSION's native conversation must stay in place, or nil."
  (let ((block (plist-get (romacs-agent-driver-state session) :renew-block)))
    (when (and block (equal (car block) (romacs-agent--native-id session)))
      (cdr block))))

(defun romacs-agent-renew--check-obstacle (session)
  "Refuse to renew SESSION when its conversation must stay in place."
  (when-let* ((reason (romacs-agent-renew--obstacle session)))
    (user-error "%s" reason)))

(defun romacs-agent-renew--check (session)
  "Refuse (`user-error') to renew SESSION now."
  (unless (romacs-agent--harness-get session :renew)
    (user-error "%s cannot renew a conversation" (romacs-agent--harness-get session :display)))
  (romacs-agent-renew--check-obstacle session)
  (when (romacs-agent-interrupted session)
    (user-error "The turn in %s was interrupted. If it did not resume, send a message before renewing" (romacs-agent-title session)))
  (when (or (not (romacs-agent--harness-free-p session)) (romacs-agent-pending-selection session) (romacs-agent-renew--unechoed-p session))
    (user-error "Session %s is busy. Wait for the turn or settings change to finish before renewing" (romacs-agent-title session)))
  (when (romacs-agent--held-p session)
    (user-error "Session %s is renewing or rolling back already" (romacs-agent-title session))))

(defun romacs-agent-renew--await (session token then)
  "Call THEN once SESSION's renew note is folded, while TOKEN holds it."
  (letrec ((waiter (lambda (seen event)
                     (cond ((not (eq (romacs-agent-renew--holder session) token))
                            (remove-hook 'romacs-agent-event-functions waiter))
                           ((and (eq seen session) (eq (plist-get event :type) 'renewed))
                            (remove-hook 'romacs-agent-event-functions waiter)
                            (funcall then))))))
    (add-hook 'romacs-agent-event-functions waiter)))

(defun romacs-agent-renew (session &optional why then continuation target)
  "Go on with SESSION in a new conversation of its harness, its first
message carrying a brief of this one; WHY says what for (journaled).
CONTINUATION, when given, is the next prompt if no message is waiting.
TARGET, a plist (:harness :provider :model :effort), is another harness
to go on in (`romacs-agent-switch-harness'); (:clear t), a conversation
of its own harness with nothing carried over (`romacs-agent-clear-soon').
Neither asks the harness for a note.  Call THEN, when given, with
the outcome: (:done NATIVE), NATIVE the new conversation's id or nil
until its harness names it, or (:error MESSAGE).  Refused at once
\(`user-error') while SESSION is busy, held, or its harness cannot renew
this conversation."
  (if (plist-get target :harness) (romacs-agent-renew--check-switch session target) (romacs-agent-renew--check session))
  (let* ((then (or then (romacs-agent-renew--told session (if (plist-get target :harness) "Switch" "Renewal"))))
         (token (romacs-agent-renew--make :why why :continuation continuation :target target :then then))
         (fail (lambda (message)
                 (when (eq (romacs-agent-renew--holder session) token)
                   (romacs-agent-renew--release session token)
                   (funcall then (list :error message))))))
    ;; Held from here: messages sent meanwhile wait for the new conversation.
    ;; The journal is read after: at a turn's end, before what waits for it.
    (romacs-agent-renew--hold session token)
    ;; What its harness is owed now goes with it, whatever ends its run.
    (romacs-agent-renew--note-owed session)
    (romacs-agent--changed session)
    (run-at-time
     0 nil #'romacs-agent-renew--read
     session
     (lambda (summary items &optional renewed)
       (when (eq (romacs-agent-renew--holder session) token)
         (romacs-agent-renew--with-note
          session token (if target (or summary 'none) summary)
          (lambda (note source)
            (condition-case err
                (romacs-agent-renew--journal session token items note source renewed)
              (error (funcall fail (error-message-string err))))))))
     fail)))

(defun romacs-agent-renew--journal (session token items note source renewed)
  "Journal SESSION's renewal from ITEMS and NOTE, whose origin is SOURCE.
RENEWED means the turns counted may all precede the last renewal."
  (when (eq (romacs-agent-renew--holder session) token)
    (let* ((target (romacs-agent-renewal-target token))
           (switch (plist-get target :harness))
           (from (progn (unless switch (romacs-agent-renew--check-obstacle session))
                        (romacs-agent--native-id session)))
           (history (if (plist-get target :clear) ""
                      (when (and (not renewed) (null note) (null items) (> (romacs-agent-turns session) 0)
                                 (not (eq (plist-get (romacs-agent-driver-state session) :renew-kind) 'clear)))
                        (user-error "No transcript or summary for renewal. The conversation is unchanged"))
                      (romacs-agent-handoff-history
                       (if note (cons (list :role 'context :text (concat romacs-agent-renew--note-head note)) items)
                         items))))
           (brief (if (string-empty-p history) ""
                    (romacs-agent--frame-history (format romacs-agent-renew--head from) history)))
           (native (funcall (if switch (plist-get (romacs-agent--driver-of switch) :renew)
                              (romacs-agent--harness-get session :renew))
                            session)))
      (setf (romacs-agent-renewal-phase token) 'submitted)
      (romacs-agent-renew--await
       session token
       (lambda ()
         (let ((result (condition-case err
                           (progn (romacs-agent-renew--finish session native) (list :done native))
                         (error (list :error (error-message-string err))))))
           (romacs-agent-renew--release session token)
           (funcall (romacs-agent-renewal-then token) result))))
      (romacs-agent--note session (apply #'romacs-mcp--object "type" "renew" "from" from "to" (or native :null)
                                         "why" (or (romacs-agent-renewal-why token) :null) "summary" source
                                         "brief" brief "handoff" history
                                         "continue" (or (romacs-agent-renewal-continuation token) :null)
                                         "context" (or (romacs-agent-context-used session) :null)
                                         (and switch (romacs-agent-renew--target-fields target)))))))

;;; Another harness

(defun romacs-agent-renew--target-fields (target)
  "TARGET (`romacs-agent-renew''s) as a renew note's fields."
  (list "romacsOwn" (or (plist-get target :own) :null)
        "userContinue" (or (plist-get target :user) :false)
        "continueFrom" (if-let* ((sender (plist-get target :sender))) (romacs-agent--message-json sender) :null)
        "harness" (symbol-name (plist-get target :harness)) "provider" (plist-get target :provider)
        "model" (or (plist-get target :model) :null) "effort" (or (plist-get target :effort) :null)))

(defun romacs-agent-renew--pending-target (session)
  "The switch SESSION folded and has yet to apply, even on a ring host."
  (let ((target (romacs-agent-renewing session)))
    (and (consp target) (not (eq (plist-get target :harness) (romacs-agent-harness session))) target)))

(defun romacs-agent-renew--check-switch (session target)
  "Refuse (`user-error') to switch SESSION to TARGET now: an instance of
another harness, enabled, with no turn of SESSION's running.  A turn cut
off at its limit is no obstacle: the new harness starts from the brief."
  (let* ((provider (plist-get target :provider))
         (instance (or (romacs-agent--configured provider) (user-error "No agent provider %s" provider))))
    (when (eq (plist-get target :harness) (romacs-agent-harness session))
      (user-error "%s runs %s already: move it instead" (romacs-agent-title session) (romacs-agent-harness session)))
    (unless (plist-get instance :enabled) (user-error "Agent provider %s is disabled" provider))
    (romacs-agent--permission-options session (plist-get target :harness))
    (romacs-agent--check-config-dir provider (romacs-agent--config-dir instance))
    (unless (and (romacs-agent--harness-free-p session) (not (romacs-agent-startup-pending session))
                 (not (eq (romacs-agent-state session) 'starting)))
      (user-error "Session %s is busy: switch it when its turn ends" (romacs-agent-title session)))
    (when (romacs-agent--held-p session)
      (user-error "Session %s is renewing or rolling back already" (romacs-agent-title session)))))

(defun romacs-agent-renew--commit-switch (session target native)
  "Commit NATIVE and TARGET together, retaining SESSION's earlier history."
  (let* ((instance (romacs-agent--configured (plist-get target :provider)))
         (options (romacs-agent--without (romacs-agent-options session) '(:model :effort :turn-effort :mode :plan :plan-from :fork)))
         (options (append options (romacs-agent--permission-options session (plist-get target :harness))
                          (and (plist-get target :model) (list :model (plist-get target :model)))
                          (and (plist-get target :effort) (list :effort (plist-get target :effort)))))
         (imported (romacs-agent-imported session)))
    (when (and imported (not (plist-get imported :harness)))
      (setf (romacs-agent-imported session) (append imported (list :harness (romacs-agent-harness session)))))
    (romacs-agent--seed-segments session)
    (when (and native (not (romacs-agent--legacy-incomplete-p session)))
      (romacs-agent--record-segment session (plist-get target :harness) (romacs-agent--config-dir instance) native))
    (apply #'romacs-agent--manifest-put
           session "harness" (symbol-name (plist-get target :harness)) "provider" (plist-get target :provider)
           "configDir" (or (romacs-agent--config-dir instance) :null)
           "harnessSession" (or native :null)
           ;; Records from the first are read under the harness they began in.
           "startHarness" (symbol-name (romacs-agent--start-harness session))
           "options" (romacs-agent--options-object options)
           "imported" (if-let* ((imported (romacs-agent-imported session)))
                          (romacs-mcp--object "path" (plist-get imported :path) "size" (plist-get imported :size)
                                              "harness" (symbol-name (plist-get imported :harness)))
                        :null)
           ;; A selection asked of the old harness goes with it.
           "switch" :null
           (when (romacs-agent-segments session)
             (list "segments" (romacs-agent--segments-object (romacs-agent-segments session)))))
    (romacs-agent--cancel-select session)
    (setf (romacs-agent-options session) options (romacs-agent-pending-selection session) nil)))

(defun romacs-agent-renew--switch-to (session target)
  "SESSION runs TARGET's harness from here, its old run gone: the next
run's note says so to every replay (`romacs-agent--run-note')."
  (setf (romacs-agent-harness session) (plist-get target :harness)
        (romacs-agent-provider session) (plist-get target :provider)
        (romacs-agent-config-dir session) (romacs-agent--config-dir (romacs-agent--configured (plist-get target :provider)))
        (romacs-agent-driver session) nil
        (romacs-agent-limited session) nil
        (romacs-agent-model session) (plist-get target :model))
  (romacs-agent--changed session))

(defun romacs-agent-renew--resume-target (session)
  "Apply SESSION's pending switch once, even after a shutdown timeout."
  (when-let* ((target (romacs-agent-renew--pending-target session)))
    (romacs-agent-renew--switch-to session target)))

(setq romacs-agent--resume-target-function #'romacs-agent-renew--resume-target)

(defun romacs-agent-switch-harness (session provider &optional model effort next then)
  "Continue SESSION in a new conversation under PROVIDER on MODEL at EFFORT.
A harness symbol selects its pool (`romacs-agent-pool-pick').  Nil model
or effort uses its default.  Keep the id, chat, task, parent and records.
Brief the new conversation on this one (`romacs-agent-renew').  NEXT is
an item with its sender or a Romacs prompt if no message waits.  With
neither, use `romacs-agent-switch-prompt'.  THEN receives the outcome."
  (let* ((instance (or (if (symbolp provider) (romacs-agent-pool-pick provider) (romacs-agent--configured provider))
                       (user-error "No agent provider %s" provider)))
         (item (cond ((consp next) next)
                     (next (romacs-agent-item next))
                     (t (romacs-agent-switch-default-item session)))))
    (romacs-agent-renew session "switch" then (romacs-agent-item-text item)
                        (list :harness (plist-get instance :harness) :provider (plist-get instance :name)
                              :own (romacs-agent-item-own item)
                              :user (romacs-agent-item-user item) :sender (car (romacs-agent-item-messages item))
                              :model model :effort effort))))

(defun romacs-agent-renew--read (session then fail)
  "Call THEN with SESSION's compaction summary, brief items and whether a
prior renewal was found.  Call FAIL with why if the read failed.
Clearing carries nothing forward and needs no transcript."
  (let ((token (romacs-agent-renew--holder session)))
    (if (and token (plist-get (romacs-agent-renewal-target token) :clear))
        (funcall then nil nil)
      (romacs-agent-renew--read-worker session then fail))))

(defun romacs-agent-renew--read-worker (session then fail)
  "Read SESSION through its current end in a worker and call THEN or FAIL."
  (let ((future (condition-case err
                    (isolate-spawn 'romacs-agent-renew--thread (romacs-agent-dir session) (romacs-agent--journal-end session)
                                   :name "romacs-agent renew"
                                   ;; A worker of its own: one the user waits for
                                   ;; never queues behind background moves.
                                   :fresh t
                                   :require (append '(romacs-agent)
                                                    (romacs-agent--driver-features)
                                                    '(romacs-agent-events romacs-agent-renew))
                                   :bindings (romacs-agent--fold-bindings (mapcar #'car romacs-agent--drivers)))
                  (error (funcall fail (error-message-string err)) nil))))
    (when future
      (isolate-on-done
       future
       (lambda (done)
         ;; Its own worker, done with: let go, answered or not.
         (when-let* ((worker (ignore-errors (isolate-future-isolate done)))) (ignore-errors (isolate-retire worker)))
         (let ((answer (condition-case err (isolate-await done)
                         (error (list :failed (error-message-string err))))))
           (when (eq (car-safe answer) :unread)
             (dolist (entry (cadr answer))
               (romacs-agent--unread (car entry) "unreadable" (cdr entry)))
             (setq answer (cddr answer)))
           (pcase answer
             (`(:failed ,why) (funcall fail why))
             (`(,summary ,items ,renewed) (funcall then summary items renewed))
             (other (funcall fail (format "the worker answered %S" other))))))))))

(defun romacs-agent-renew--thread (dir end)
  "Read DIR through END and return any unread segments for the main VM."
  (let* ((romacs-agent--audit-counts (make-hash-table :test #'equal))
         (result (condition-case err (romacs-agent-renew--history dir end)
                   ((romacs-agent-history-unreadable file-error)
                    (list :failed (concat (error-message-string err) ". The conversation is unchanged")))))
         failures)
    (maphash (lambda (key count)
               (when (equal (cadr key) "unreadable") (push (cons (car key) count) failures)))
             romacs-agent--audit-counts)
    (if failures (cons :unread (cons failures result)) result)))

(defun romacs-agent-renew--history (dir end)
  "In a worker VM, return (SUMMARY ITEMS RENEWED) through DIR's END."
  (let* ((load-path load-path)
         (romacs-agent--sessions (make-hash-table :test #'equal))
         (_ (romacs-agent--load-driver-sources romacs-agent--fold-drivers))
         (manifest (romacs-agent--read-json (expand-file-name "manifest.json" dir)))
         (session (romacs-agent--of-manifest dir manifest)))
    ;; Replay starts on the first harness.  A native transcript belongs
    ;; to the current one, even when an earlier run left a journal.
    (setf (romacs-agent-harness session) (intern (gethash "harness" manifest)))
    (if (romacs-agent--ring-host-p session)
        (list nil (romacs-agent-handoff-native-items session t) nil)
      (let* ((note (romacs-agent-renew--last-note session))
             (from (and note (romacs-agent-renew--place-of session (gethash "seq" note))))
             (events (romacs-agent-events session end from)))
        (list (romacs-agent-renew--compaction events)
              (or (romacs-agent-handoff-conversation events session)
                  (and (not note) (romacs-agent-handoff-native-items session)))
              (and note t))))))

(defun romacs-agent-renew--last-note (session)
  "The record of SESSION's last renewal note, or nil.  Only a record that
holds the note's own type is parsed: text that speaks of renewals, its
quotes escaped, never matches."
  (romacs-agent--journal-last session '("\"type\":\"renew\"") (lambda (record) (romacs-agent--note-p record "renew"))))

(defun romacs-agent-renew--place-of (session seq)
  "The place at which SESSION's record SEQ begins, or nil."
  (if (romacs-agent-events-p session) seq (romacs-agent--journal-file-after session seq nil t)))

(defun romacs-agent-renew--compaction (events)
  "The summary of the compaction its harness made since its last turn
ended, in EVENTS (`romacs-agent-events'), or nil."
  (cl-loop for event in (reverse events)
           until (eq (plist-get event :type) 'done)
           when (and (eq (plist-get event :type) 'compacted) (stringp (plist-get event :text))
                     (not (string-empty-p (string-trim (plist-get event :text)))))
           return (string-trim (plist-get event :text))))

(defun romacs-agent-renew--with-note (session token summary then)
  "Call THEN with the note SESSION's brief leads with and where it came
from (`compaction', `note' or `selection', with no note), once known:
SUMMARY, its harness's own compaction summary newer than its last turn
\(`romacs-agent-renew--compaction'); else, as
`romacs-agent-renew-summary' says and with its harness there to ask, the
note it writes in one more turn (Romacs's own: `romacs-agent--input');
else none.  The turn failing, or its harness ending, gives none."
  (cond
   ;; A switch asks nothing of the harness it leaves, which may be at its limit.
   ((eq summary 'none) (funcall then nil "selection"))
   (summary (funcall then summary "compaction"))
   ((not (and (eq romacs-agent-renew-summary 'note)
              (romacs-agent--harness-live-p session) (romacs-agent--ready-p session)))
    (funcall then nil "selection"))
   (t
    ;; Its own turn's end only: begun by the note's prompt read back.
    (letrec ((asked nil)
             (waiter (lambda (seen event)
                       (cond ((not (eq (romacs-agent-renew--holder session) token))
                              (remove-hook 'romacs-agent-event-functions waiter))
                             ((not (eq seen session)))
                             ((and (eq (romacs-agent--own-type seen event) 'input) (equal (plist-get event :own) "renew-note"))
                              (setq asked t))
                             ((and (eq (plist-get event :type) 'done)
                                   (not (and asked (equal (romacs-agent-own-turn session) "renew-note")))))
                             ((memq (romacs-agent--own-type seen event) '(done exit))
                              (remove-hook 'romacs-agent-event-functions waiter)
                              (let ((note (and (eq (plist-get event :type) 'done) (not (plist-get event :error))
                                               (stringp (plist-get event :text))
                                               (string-trim (plist-get event :text)))))
                                ;; After the event is folded: the journal is
                                ;; written to from the command loop.
                                (run-at-time 0 nil then (and note (not (string-empty-p note)) note)
                                             (if (and note (not (string-empty-p note))) "note" "selection"))))))))
      (setf (romacs-agent-renewal-waiter token) waiter)
      (add-hook 'romacs-agent-event-functions waiter)
      ;; Written now, through its hold, or not at all.
      (let ((item (romacs-agent-item romacs-agent-renew--note-prompt :own "renew-note" :token token)))
        (condition-case nil
            ;; Never left queued, however this ends (a quit too): at the
            ;; queue's head it would hold everything behind it.
            (unwind-protect
                (progn (romacs-agent--admit session item t)
                       (when (memq item (romacs-agent-queue session)) (error "Not written")))
              (romacs-agent--dequeue session item))
          ;; A quit too: the renewal goes on without its note, and lets go
          ;; of its hold as it does.
          ((quit error) (remove-hook 'romacs-agent-event-functions waiter)
           (funcall then nil "selection"))))))))

(defvar romacs-agent-renew--finishing (make-hash-table :test #'eq :weakness 'key)
  "Sessions whose journaled renewal is being finished: once each.")

(defun romacs-agent-renew--owed-now (session)
  "The turns SESSION's harness is owed now, by its driver's :owed-turns."
  (funcall (or (romacs-agent--harness-get session :owed-turns) #'ignore) session))

(defun romacs-agent-renew--note-owed (session)
  "Keep what SESSION's harness is owed as turns now, for its renewal."
  (if-let* ((owed (romacs-agent-renew--owed-now session)))
      (puthash session owed romacs-agent-renew--owed)
    (remhash session romacs-agent-renew--owed)))

(defun romacs-agent-renew--keep-owed (session event)
  "While a renewal (not a rollback) holds SESSION, keep what its harness
is owed as turns as each startup or debt EVENT (a handshake) changes it;
an exit, clearing its run's state, leaves the last kept."
  (when (and (eq (romacs-agent--own-type session event) 'handshake)
             (or (romacs-agent-renew--holder session) (romacs-agent-renewing session)))
    (romacs-agent-renew--note-owed session)))

(add-hook 'romacs-agent-event-functions #'romacs-agent-renew--keep-owed)

(defun romacs-agent-renew--finish (session native)
  "Finish SESSION's accepted renewal to conversation NATIVE: its manifest
says so, and its harness runs anew on it.  Once: its new run's note ends it."
  (unless (gethash session romacs-agent-renew--finishing)
    (puthash session t romacs-agent-renew--finishing)
    ;; Failing before a run is under way: none is, and it may be tried again.
    (condition-case err
        (progn (romacs-agent-renew--commit session native (romacs-agent-renew--pending-target session))
               ;; Keep missed steers ahead of queued messages across the new run.
               (when-let* ((owed (or (romacs-agent-renew--owed-now session) (gethash session romacs-agent-renew--owed))))
                 (cl-loop for (text images messages arrivals) in (reverse owed) do
                   (when arrivals (setq text (propertize text 'romacs-agent-notice (car arrivals))))
                   (romacs-agent--enqueue-first session (romacs-agent-item text :images images :messages messages :kind 'next))))
               (remhash session romacs-agent-renew--owed)
               (let ((token (romacs-agent-renew--holder session)))
                 ;; A queued message promises a resume.  An explicit renewal
                 ;; begun on an already stopped session also goes ahead.
                 (unless (and (or (null token) (eq (romacs-agent-renewal-phase token) 'stopped))
                              (romacs-agent-stopped session) (null (romacs-agent-queue session)))
                   (romacs-agent--relaunch session))))
      (error (remhash session romacs-agent-renew--finishing)
             (signal (car err) (cdr err))))))

(defun romacs-agent-renew--unfinished (session)
  "Finish SESSION's renewal if one is journaled that no run followed."
  (when (and (romacs-agent-renewing session) (eq (romacs-agent-loaded (romacs-agent-id session)) session))
    (condition-case err (romacs-agent-renew--finish session (romacs-agent-harness-session session))
      (error (romacs-agent--raise session (list :type 'error :text (format "Renewal not finished: %s"
                                                                           (error-message-string err))))))))

(defun romacs-agent-renew--restored ()
  "Finish every renewal journaled that no run of its harness followed, of
the sessions no supervisor runs for: one that runs replays first, and is
finished once its replay is over (`romacs-agent-caught-up-functions')."
  (dolist (session (romacs-agent-sessions))
    (unless (process-live-p (romacs-agent-connection session))
      (romacs-agent-renew--unfinished session))))

(defun romacs-agent-renew--ran (session event)
  "A run started for SESSION (EVENT its note): a renewal finishing is done.
Its launch failed instead (`unstarted'): the renewal, journaled, waits
for the next resume, which finishes it, and SESSION's view says so."
  (pcase (romacs-agent--own-type session event)
    ('run (remhash session romacs-agent-renew--finishing))
    ('unstarted
     (remhash session romacs-agent-renew--finishing)
     (when (romacs-agent-renewing session)
       (romacs-agent--raise session (list :type 'error
                                          :text (substitute-command-keys
                                                 "Renewal not finished: resume the session (\\<romacs-agent-menu-map>\\[romacs-agent-chat-resume] in its actions menu) to finish it")))))))

(add-hook 'romacs-agent-restored-hook #'romacs-agent-renew--restored)
(add-hook 'romacs-agent-caught-up-functions #'romacs-agent-renew--unfinished)

(defun romacs-agent-renew--loaded (session _manifest)
  "A session loaded with no supervisor running it, by a restore, a worker's
fold or when first asked for: a renewal it journaled is finished before
anything resumes its old harness."
  (unless (process-live-p (romacs-agent-connection session))
    (romacs-agent-renew--unfinished session)))

(add-hook 'romacs-agent-loaded-functions #'romacs-agent-renew--loaded)
(add-hook 'romacs-agent-event-functions #'romacs-agent-renew--ran)

(defun romacs-agent-renew--commit (session native &optional target)
  "SESSION's manifest names its new conversation NATIVE (nil: its harness
names it), and it is no fork now: its next run begins the new one.
When TARGET is non-nil, NATIVE belongs to TARGET's harness and instance."
  (if target
      ;; A retry after a failed stop already has the translated permissions.
      (unless (equal (symbol-name (plist-get target :harness)) (gethash "harness" (romacs-agent--manifest-of session)))
        (romacs-agent-renew--commit-switch session target native))
    (when (plist-member (romacs-agent-options session) :fork)
      (romacs-agent--set-options session (romacs-agent--without (romacs-agent-options session) '(:fork))))
    (romacs-agent--put-harness-session session native "checkpoint"
                                       (or (romacs-agent-checkpoint--record session) :null))
    (romacs-agent-checkpoint-verify session native))
  (romacs-agent--changed session))

;;; At its turn's end

(defvar romacs-agent-renew--wanted (make-hash-table :test #'eq :weakness 'key)
  "Sessions to renew once their turn ends: to WHY, to (:switch PROVIDER
MODEL EFFORT NEXT THEN) for a switch (`romacs-agent-switch-harness-soon'), or
to (:clear) to clear (`romacs-agent-clear-soon').")

(defun romacs-agent-renew-soon (session &optional why)
  "Renew SESSION now when it is idle, else once its running turn ends.
Return `now' or `soon'."
  (unless (romacs-agent--harness-get session :renew)
    (user-error "%s cannot renew a conversation" (romacs-agent--harness-get session :display)))
  (romacs-agent-renew--check-obstacle session)
  (if (condition-case nil (progn (romacs-agent-renew--check session) t) (user-error nil))
      (progn (romacs-agent-renew session why) 'now)
    (puthash session (or why "asked") romacs-agent-renew--wanted)
    'soon))

(defun romacs-agent-switch-harness-soon (session provider &optional model effort next then)
  "Switch SESSION to PROVIDER, another harness, on MODEL at EFFORT, told
NEXT, THEN told the outcome (`romacs-agent-switch-harness'): now when it
is idle, else once its running turn ends.  Return `now' or `soon'."
  (let ((instance (or (if (symbolp provider) (romacs-agent-pool-pick provider) (romacs-agent--configured provider))
                      (user-error "No agent provider %s" provider))))
    (when (eq (plist-get instance :harness) (romacs-agent-harness session))
      (user-error "%s runs %s already: move it instead" (romacs-agent-title session) (romacs-agent-harness session))))
  (cond ((romacs-agent--held-p session)
         (user-error "Session %s is renewing or rolling back: switch it after" (romacs-agent-title session)))
        ((romacs-agent--harness-free-p session)
         (romacs-agent-switch-harness session provider model effort next then)
         'now)
        ;; Only a turn's end is waited for: it comes.
        ((memq (romacs-agent-state session) '(running waiting-approval))
         ;; One switch waits at a time: a selection within its harness goes.
         (romacs-agent-renew--drop-selection session)
         (puthash session (list :switch provider model effort next then) romacs-agent-renew--wanted)
         ;; Its views show the switch waiting (`romacs-agent-renew-pending-switch').
         (romacs-agent--changed session)
         'soon)
        (t (user-error "Session %s is starting: switch it after" (romacs-agent-title session)))))

(defun romacs-agent-renew--drop-selection (session)
  "Drop the selection SESSION waits to make within its harness, if armed."
  (when (eq (plist-get (romacs-agent-pending-selection session) :state) 'armed)
    (romacs-agent--cancel-select session)
    (setf (romacs-agent-pending-selection session) nil)
    (romacs-agent--keep-switch session)))

(defun romacs-agent-renew--drop-wanted (session reason)
  "Drop SESSION's deferred request if REASON supersedes it.
Stop drops all, exit drops switches and clears, selection only switches."
  (let* ((wanted (gethash session romacs-agent-renew--wanted))
         (kind (car-safe wanted)))
    (when (pcase reason ('stop wanted) ('exit (memq kind '(:clear :switch))) ('selection (eq kind :switch)))
      (remhash session romacs-agent-renew--wanted)
      (romacs-agent--changed session)
      (when (and (memq reason '(stop exit)) (memq kind '(:clear :switch)))
        (let ((what (if (eq kind :clear) "clear" "switch"))
              (why (if (eq reason 'stop) "stopped" "the harness ended")))
          (romacs-agent--raise session (list :type 'status :text (format "%s dropped: %s" what why)))))
      (when-let* (((eq reason 'stop)) ((eq kind :switch)) (then (nth 5 wanted)))
        (romacs-agent--call-guarded "switch" then '(:error "stopped")))
      t)))

(defun romacs-agent-run-on-harness (session provider)
  "The harness SESSION runs under PROVIDER (`romacs-agent-run-on'): its own
for nil or its own account, configured or no longer; a harness's symbol
for its pool; else that instance's."
  (cond ((or (null provider) (equal provider (plist-get (romacs-agent--wanted session) :provider)))
         (romacs-agent-harness session))
        ((symbolp provider) provider)
        (t (plist-get (or (romacs-agent--configured provider) (user-error "No agent provider %s" provider))
                      :harness))))

(defun romacs-agent-run-on (session provider model effort &optional next then)
  "Run SESSION on MODEL at EFFORT under instance PROVIDER, or its harness's
pool when a symbol: within its harness from its next turn on, the same
conversation (`romacs-agent-select'); another harness's in a new
conversation briefed on this one, told NEXT, now when it is idle, else once
its turn ends, THEN told the outcome (`romacs-agent-switch-harness-soon').
Return nil when nothing changes, else `selected', `now' or `soon'."
  (if (eq (romacs-agent-run-on-harness session provider) (romacs-agent-harness session))
      (let ((selected (romacs-agent-select session model effort
                                           (if (stringp provider) provider
                                             (plist-get (romacs-agent--wanted session) :provider)))))
        ;; One switch waits at a time: this one replaces another harness's.
        (and (or (romacs-agent-renew--drop-wanted session 'selection) selected) 'selected))
    (romacs-agent-switch-harness-soon session provider model effort next then)))

(defun romacs-agent-renew-pending-switch (session)
  "The harness switch SESSION waits for its turn's end to make
\(`romacs-agent-switch-harness-soon'), a plist (:provider :harness :model
:effort), or nil."
  (pcase (gethash session romacs-agent-renew--wanted)
    (`(:switch ,provider ,model ,effort . ,_)
     (list :provider (if (symbolp provider) nil provider)
           :harness (if (symbolp provider) provider (plist-get (romacs-agent--configured provider) :harness))
           :model model :effort effort))))

(defun romacs-agent-clear-soon (session)
  "Clear SESSION's conversation: go on in a new one of its harness with
nothing of this one carried over, its id, chat and task the same
\(`romacs-agent-renew'): now when it is idle, else once its running turn
ends.  Return `now' or `soon'."
  (when (romacs-agent--per-turn-p session)
    (user-error "%s starts each turn on its own: send its next message to go on" (romacs-agent-title session)))
  (romacs-agent-renew--check-obstacle session)
  (cond ((or (romacs-agent--held-p session) (romacs-agent-startup-pending session)
             (eq (romacs-agent-state session) 'starting))
         (user-error "Session %s is starting, renewing or rolling back: clear it after"
                     (romacs-agent-title session)))
        ;; Only a turn's end is waited for: it comes.
        ((memq (romacs-agent-state session) '(running waiting-approval))
         (puthash session (list :clear) romacs-agent-renew--wanted)
         'soon)
        ((romacs-agent--harness-free-p session)
         (romacs-agent-renew session "clear" (romacs-agent-renew--told session "Clear") nil '(:clear t))
         'now)
        (t (user-error "Session %s is busy: clear it after" (romacs-agent-title session)))))

(defun romacs-agent-renew--told (session what)
  "A renewal's THEN for SESSION: its failure said in its chat as WHAT's."
  (lambda (outcome)
    (when (and (eq (car outcome) :error) (not (equal outcome '(:error "stopped"))))
      (romacs-agent--raise session (list :type 'error :text (format "%s failed: %s" what (cadr outcome)))))))

(romacs-agent-define-slash-command
 "clear" "Start a new conversation in this session, nothing of this one carried over."
 (lambda (session _args)
   (pcase (romacs-agent-clear-soon session)
     ('now "Clearing: the next message starts a new conversation")
     (_ "Clears once this turn ends"))))

(defun romacs-agent-renew--full (session)
  "SESSION's share of its context window used, when past
`romacs-agent-renew-at' and its window known, else nil."
  (let ((used (romacs-agent-context-used session)) (window (romacs-agent-context-window session)))
    (and romacs-agent-renew-at (numberp used) (numberp window) (> window 0)
         (>= (/ (float used) window) romacs-agent-renew-at)
         (/ (float used) window))))

(defun romacs-agent-renew-threshold (session)
  "The share of its model's context window at which SESSION renews by
itself at a turn's end (`romacs-agent-renew-at'), for a view to show; nil
when auto-renewal is off, barred for this conversation, or already
done from it."
  (and romacs-agent-renew-at (romacs-agent--harness-get session :renew)
       (not (romacs-agent--harness-get session :manual-renew-only))
       (not (romacs-agent-renew--obstacle session))
       (not (equal (gethash session romacs-agent-renew--automatic) (romacs-agent--native-id session)))
       romacs-agent-renew-at))

(defun romacs-agent-renew--why-now (session)
  "Why SESSION renews at its turn's end now: asked to, or its context
full (`romacs-agent-renew--full'), once a conversation; else nil."
  (or (gethash session romacs-agent-renew--wanted)
      (when-let* (((romacs-agent--work-turn-p (romacs-agent-own-turn session)))
                  ((not (romacs-agent-limited session)))
                  ((romacs-agent-renew-threshold session))
                  (full (romacs-agent-renew--full session))
                  ((romacs-agent--harness-quiet-p session)))
        (format "context %d%%" (round (* 100 full))))))

(defun romacs-agent-renew--at-end (session event)
  "Renew SESSION at EVENT, its turn's end, when it was wanted or its
context is full.  Its harness ending instead drops a clear or a switch
asked for: it was for the turn that ran."
  (when (eq (romacs-agent--own-type session event) 'exit) (romacs-agent-renew--drop-wanted session 'exit))
  (when (and (eq (romacs-agent--own-type session event) 'done)
             (romacs-agent--live-p session)
             (not (romacs-agent--held-p session)))
    (when-let* ((why (romacs-agent-renew--why-now session))
                ((not (and (eq (car-safe why) :clear)
                           (progn (remhash session romacs-agent-renew--wanted)
                                  (condition-case err (romacs-agent-renew session "clear" (romacs-agent-renew--told session "Clear")
                                                                          nil '(:clear t))
                                    (user-error (romacs-agent--raise session (list :type 'error :text (error-message-string err)))))
                                  t))))
                ((not (and (eq (car-safe why) :switch)
                           (progn (remhash session romacs-agent-renew--wanted)
                                  (condition-case err (apply #'romacs-agent-switch-harness session (cdr why))
                                    (user-error (romacs-agent--raise session (list :type 'error :text (error-message-string err)))))
                                  t)))))
      ;; Now, the event folded: held before the messages that waited for
      ;; this end are sent (they go to the new conversation).  The work
      ;; itself comes after (`romacs-agent-renew').
      (when (condition-case nil (progn (romacs-agent-renew--check session) t) (user-error nil))
        ;; By itself: once a conversation.
        (let ((automatic (not (gethash session romacs-agent-renew--wanted))))
          (when automatic
            (puthash session (romacs-agent--native-id session) romacs-agent-renew--automatic))
          (remhash session romacs-agent-renew--wanted)
          (romacs-agent-renew session why nil
                              (when (and automatic (not (plist-get event :error)))
                                romacs-agent-renew--continue-prompt)))))))

(add-hook 'romacs-agent-event-functions #'romacs-agent-renew--at-end)

(provide 'romacs-agent-renew)
;;; romacs-agent-renew.el ends here
