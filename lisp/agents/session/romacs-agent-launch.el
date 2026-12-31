;;; romacs-agent-launch.el --- Prompt delivery, supervisor launch and resume -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Execution and supervisor launch layer for `romacs-agent':
;; - Prompt/message envelope formatting and sending to persistent or
;;   per-turn harnesses (`romacs-agent--input', `romacs-agent--turn').
;; - Manifest writing and `romacs-agent-host' launching (`romacs-agent--launch').
;; - Working directory recovery, fork notes and resuming sessions
;;   (`romacs-agent-resume', `romacs-agent--continue').

;;; Code:
(require 'cl-lib)
(require 'json)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-project-environment)
(require 'romacs-agent-providers)
(require 'romacs-agent-transport)
(require 'romacs-agent-journal)
(require 'romacs-agent-events)
(require 'romacs-agent-relay)
(require 'romacs-agent-state)
(require 'romacs-agent-lease)
(require 'romacs-agent-attach)
(require 'romacs-agent-line)
(require 'romacs-agent-attempt)
(require 'romacs-agent-incoming)
(require 'romacs-agent-ends)

(declare-function romacs-agent-history-conversation-log-p "romacs-agent-history-read" (session))

;;; Prompt delivery and per-turn harnesses

(defun romacs-agent--turn-answers-p (receiver message)
  "Whether RECEIVER's turn's reply answers MESSAGE: one from its parent,
which a successful reply wakes by RECEIVER's wake rule.  Under the rules
none and failure it does not, so a call answers the message."
  (and receiver (equal (plist-get message :kind) "parent")
       (plist-get (plist-get message :from) :session) (not (plist-get message :wake))
       (romacs-agent-tools--reply-wakes-p (romacs-agent-tools--wake-rule receiver))))

(defun romacs-agent--message-reply-line (message &optional receiver)
  "The line saying how to answer MESSAGE, which RECEIVER gets, with its
own id or address filled in: never left for the receiver to guess.  One
channel each: the turn's reply when it reaches the sender
\(`romacs-agent--turn-answers-p'), else the call to make."
  (let* ((from (plist-get message :from))
         (address (plist-get from :address))
         (external (and address (romacs-agent--external-reply-line address receiver))))
    (cond ((romacs-agent--turn-answers-p receiver message)
           romacs-agent--parent-reply-line)
          (external external)
          ((plist-get from :session)
           (format "Reply to %s with romacs_task_reply(messageId=\"%s\", text=...)."
                   (if (plist-get message :wake) "this result" "this message")
                   (romacs-agent--attribute (plist-get message :id))))
          (t "Its sender is outside Romacs and has no reply route: it reads only your turn's reply."))))

(defun romacs-agent--envelope-order (message)
  "The attributes saying MESSAGE's number, as its receiver's parent
numbers its messages, when it was sent (`romacs-agent-sent-numbered'),
and the numbers of those with it in one turn it supersedes where they
conflict (`romacs-agent--superseding')."
  (concat (if-let* ((number (plist-get message :number))) (format " number=\"%d\"" number) "")
          (if-let* ((sent (plist-get message :sent)))
              (format-time-string " sent=\"%F %T\"" (seconds-to-time sent)) "")
          (if-let* ((older (plist-get message :supersedes)))
              (format " supersedes=\"%s where they conflict\"" (mapconcat #'number-to-string older ", ")) "")))

(defun romacs-agent--superseding (messages)
  "MESSAGES, one turn's, its newest saying which of the rest it supersedes
\(:supersedes) when all are its parent's numbered ones, two or more; none
does when another sender's is among them."
  (if (or (null (cdr messages)) (not (cl-every (lambda (m) (plist-get m :number)) messages))) messages
    (let ((numbers (sort (mapcar (lambda (m) (plist-get m :number)) messages) #'<)))
      (mapcar (lambda (m) (if (eql (plist-get m :number) (car (last numbers)))
                              (append m (list :supersedes (butlast numbers)))
                            m))
              messages))))

(defun romacs-agent--message-envelope (message text &optional receiver)
  "TEXT as its harness reads it when it comes from another session:
wrapped in a <romacs-message> naming MESSAGE (`romacs-agent-make-message'),
then the line saying how RECEIVER answers it
\(`romacs-agent--message-reply-line').
The body cannot close the envelope early."
  (let* ((from (plist-get message :from)) (reply (plist-get message :in-reply-to)))
    (concat (format "<romacs-message id=\"%s\" kind=\"%s\" from=\"%s\""
                    (romacs-agent--attribute (plist-get message :id)) (romacs-agent--attribute (plist-get message :kind))
                    (romacs-agent--attribute (or (plist-get from :name) "unknown")))
            (if (plist-get from :session) (format " from-session=\"%s\"" (romacs-agent--attribute (plist-get from :session))) "")
            ;; Its user wrote it, in that session's chat.
            (if (plist-get from :by-user) " by-user=\"true\"" "")
            (if reply (format " in-reply-to=\"%s\"" (romacs-agent--attribute reply)) "")
            (romacs-agent--envelope-order message)
            ">\n" (replace-regexp-in-string "</romacs-message" "<\\/romacs-message" text t t)
            "\n</romacs-message>\n" (romacs-agent--message-reply-line message receiver))))

(defun romacs-agent--messages-text (messages text &optional receiver)
  "What RECEIVER's harness reads of TEXT, the MESSAGES' delivery: each
message from another session in its envelope; a delegated task's results
\(each with :wake) TEXT as it is, its wakes, then a line saying how to
answer each."
  (if (cl-some (lambda (m) (plist-get m :wake)) messages)
      (concat text "\n\n" (mapconcat (lambda (m) (romacs-agent--message-reply-line m receiver)) messages "\n"))
    (mapconcat (lambda (m) (romacs-agent--message-envelope m (or (plist-get m :text) text) receiver))
               (romacs-agent--superseding messages) "\n\n")))

(defun romacs-agent--prepare-prompt (text messages time &optional session)
  "Return (PROMPT . MESSAGES) for TEXT and MESSAGES stamped with TIME, the
prompt as SESSION's harness reads it."
  (let ((stamped (mapcar (lambda (m) (plist-put (plist-put (copy-sequence m)
                                                          :text (or (plist-get m :text) text))
                                               :time time))
                        messages)))
    (cons (if (or (not stamped) (equal (plist-get (car stamped) :kind) "self")) text
            (romacs-agent--messages-text stamped text session)) stamped)))

(defun romacs-agent--input-sent (session request answering)
  "Commit a written REQUEST to SESSION, with its ANSWERING message id."
  (when (plist-get request :prefix)
    (setf (romacs-agent-brief session) nil))
  ;; Commit before observers can let a result arrive.
  (when-let* ((step (romacs-agent--written-transition (romacs-agent--echoed-p) (romacs-agent--turn-under-way-p session))))
    ;; A harness event replaces this tentative opening with its own.
    (unless (plist-get (romacs-agent-driver-state session) :turn-open)
      (romacs-agent--apply-driver-state session '(:turn-open sent)))
    ;; The write can return before its echo.  A steer keeps its turn's owner.
    (cond ((eq step 'opens)
           (romacs-agent--set-run-state session 'running)
           (setf (romacs-agent-answering session) answering
                 (romacs-agent-own-turn session) (plist-get request :own))
           (romacs-agent--after-write "romacs-agent--changed" (lambda () (romacs-agent--changed session))))
          ((romacs-agent--background-waiting-p session)
           (when-let* ((clear (romacs-agent--harness-get session :clear-background-waiting)))
             (funcall clear session))
           (romacs-agent--after-write "romacs-agent--changed" (lambda () (romacs-agent--changed session))))))
  (romacs-agent--after-write "romacs-agent-input-functions"
                            (lambda () (romacs-agent--run-hook 'romacs-agent-input-functions
                                                               session (plist-get request :id)))))

(defun romacs-agent--commit-request (session id)
  "Claim ID only if SESSION can still take the prepared input."
  (when (eq session (car romacs-agent--writing))
    (unless (and (romacs-agent--may-write-p session (cadr romacs-agent--writing))
                 (eq romacs-agent--dispatch-connection (romacs-agent-connection session)))
      (throw 'defer-input nil))
    ;; A control line used this number during preparation.  Encode again.
    (unless (= id (romacs-agent--next-request-id session)) (throw 'defer-input t)))
  (setf (romacs-agent-requests session) id))

(defun romacs-agent--input (session text &optional images messages own queued joined skills notice)
  "Write TEXT and IMAGES to SESSION.  MESSAGES are other sessions' deliveries,
OWN a Romacs prompt and NOTICE a watch or restart report.  QUEUED and JOINED
name the persisted items.  The journal keeps the original text and metadata.
The harness gets envelopes, SKILLS and any renewal brief under the same id."
  (let* ((connection (romacs-agent-connection session))
         (romacs-agent--message-uuid (romacs-agent--uuid))
         (compact (romacs-agent--compact-input session text images own messages))
         (encode (romacs-agent--harness-get session :input))
         (text (if compact (string-trim text) text))
         (images (romacs-agent--sendable-images images))
         (id (romacs-agent--next-request-id session))
         (record (funcall encode session text id))
         (prompt (romacs-agent--prepare-prompt text messages (float-time) session))
         (prefix (and (romacs-agent--work-turn-p own) (romacs-agent-brief-text session)))
         (request (list :id id :own own :queued queued :joined joined :images images :messages (cdr prompt)
                        :prefix prefix :notice notice :handoff (and prefix (plist-get (romacs-agent-brief session) :handoff))))
         ;; Resolve the parent before handing the request to the transport.
         (answering (romacs-agent--turn-answers own (cdr prompt) (romacs-agent-answering session)))
         (logged nil))
    (romacs-agent--decorate-input-record record request (eq (plist-get (romacs-agent-driver-state session) :renew-kind) 'switch))
    (let ((wire (if (functionp compact) (funcall compact record)
                  (let* ((body (if prefix (concat prefix (car prompt)) (car prompt)))
                         (romacs-agent--message-images images)
                         (romacs-agent--message-skill-spans
                          (when (and skills (not (or own messages)))
                            (romacs-agent--skill-spans body (length prefix) skills))))
                    (funcall encode session body id)))))
      (setq logged (romacs-agent--log-input session wire request text))
      (romacs-agent--owe-input session own)
      (let ((fence (romacs-agent-checkpoint-before-input session)))
        (unwind-protect
            (progn (romacs-agent--commit-request session id) (setq fence nil))
          (when fence (romacs-agent-checkpoint-deferred session fence))))
      (romacs-agent--sent (lambda () (romacs-agent--line session wire record)) t))
    ;; Written: what fails after is said, never a failed write.
    (when (eq connection (romacs-agent-connection session))
      (when logged (puthash session (car logged) romacs-agent--turn-uuids))
      (romacs-agent--after-write "romacs-agent--input-sent"
                                 (lambda () (romacs-agent--input-sent session request answering))))
    (when (and logged (not (cdr logged)))
      (romacs-agent--after-write "Sender notice" (lambda () (romacs-agent--warn-attribution session))))))

(defun romacs-agent--turn (session text &optional images messages)
  "Run one turn of SESSION's per-turn harness on prompt TEXT with the
attached IMAGES; MESSAGES as `romacs-agent--input' says.  The supervisor
journals the prompt and gives it to the harness itself, so the turn goes
on whatever becomes of this server."
  (cond ((eq session (car romacs-agent--approved-turn))
         (romacs-agent--write-turn session (cdr romacs-agent--approved-turn) text images messages))
        (romacs-agent-before-launch-functions
         (romacs-agent--checked-turn session (lambda (s) (romacs-agent--turn s text images messages))))
        (t (romacs-agent--begin-run session (lambda () (romacs-agent--write-turn session (romacs-agent--lease session) text images messages))))))

(defun romacs-agent--write-turn (session lease text images messages)
  "Write TEXT, IMAGES and MESSAGES for SESSION under LEASE."
  (let* ((input (expand-file-name "input" (romacs-agent-dir session)))
         (images (romacs-agent--with-turn-write
                  session lease
                  (lambda ()
                    (romacs-agent--check-session-config session)
                    (let* ((images (romacs-agent--sendable-images images))
                           (prepared (and messages (romacs-agent--prepare-prompt text messages (float-time) session)))
                           (prompt (or (car prepared) text)))
                      (romacs-agent--check-launch session lease)
                      (let ((coding-system-for-write 'utf-8-unix)) (write-region prompt nil input nil 'silent))
                      (set-file-modes input #o600)
                      (romacs-agent--check-launch session lease)
                      (when prepared
                        (romacs-agent--note
                         session (romacs-mcp--object "type" "messages" "text" text "prompt" (secure-hash 'sha1 prompt)
                                                     "messages" (vconcat (mapcar #'romacs-agent--message-json (cdr prepared)))))
                        (romacs-agent--check-launch session lease))
                      images)))))
    (romacs-agent--launch-turn session input images)))

(defun romacs-agent--launch-turn (session input images)
  "Launch SESSION's per-turn harness on the file INPUT and its IMAGES.
It has no deadline, so a launch that fails ends here, saying why."
  (let ((lease (romacs-agent--lease session)))
    (romacs-agent--attempt-over session)
    (romacs-agent--forget-stop session)
    (romacs-agent--clear-approvals session)
    (romacs-agent--set-run-state session 'starting)
    (romacs-agent--changed session)
    (condition-case err
        (progn
          (setf (romacs-agent-journal-start session) (romacs-agent--journal-end session))
          (romacs-agent--owe-input session nil)
          (romacs-agent--launch-under
           session lease (let ((romacs-agent--message-images images)) (romacs-agent--argv session t)) input images))
      ((error quit)
       (when (romacs-agent--leased-p session lease) (romacs-agent--launch-failed session err))
       (signal (car err) (cdr err))))
    (when (romacs-agent--leased-p session lease) (romacs-agent--attach session romacs-agent--launch-tries))))

;;; Manifest and supervisor spawning

(defun romacs-agent--manifest (session argv)
  "Write SESSION's `manifest.json' recording ARGV and current state."
  (romacs-agent--seed-segments session)
  (when (and (romacs-agent-harness-session session)
             (not (romacs-agent--legacy-incomplete-p session)))
    (romacs-agent--record-segment session (romacs-agent-harness session)
                                  (romacs-agent-config-dir session)
                                  (romacs-agent-harness-session session)))
  (romacs-agent--write-json
   (expand-file-name "manifest.json" (romacs-agent-dir session))
   (apply #'romacs-mcp--object
                       "id" (romacs-agent-id session) "harness" (symbol-name (romacs-agent-harness session))
                       "provider" (romacs-agent-provider session)
                       "configDir" (or (romacs-agent-config-dir session) :null)
                       "cwd" (romacs-agent-cwd session) "title" (romacs-agent-title session)
                       "titleAuto" (romacs-agent--title-auto-json (romacs-agent-title-auto session))
                       "imported" (let ((imported (romacs-agent-imported session)))
                                    (if imported (apply #'romacs-mcp--object "path" (plist-get imported :path)
                                                        "size" (plist-get imported :size)
                                                        (and (plist-get imported :harness)
                                                             (list "harness" (symbol-name (plist-get imported :harness)))))
                                      :null))
                       ;; Once it switched harness, the one its records began in: kept.
                       "startHarness" (or (romacs-agent--switched-from session) :null)
                       ;; A per-turn harness's thread, known before any turn when imported.
                       "harnessSession" (or (romacs-agent-harness-session session) :null)
                       "checkpoint" (romacs-agent-checkpoint-launch session)
                       "segments" (if (romacs-agent-segments session)
                                      (romacs-agent--segments-object (romacs-agent-segments session))
                                    :null)
                       "argv" (vconcat argv)
                       "toolCatalog" (romacs-mcp-tool-catalog)
                       "unit" (or (romacs-agent-unit session) :null)
                       "options" (romacs-agent--options-object (romacs-agent-options session))
                       "switch" (romacs-agent--switch-object session)
                       "seenSeq" (or (romacs-agent-seen-seq session) :null)
                       "settledSeq" (or (romacs-agent-settled-seq session) :null)
                       ;; Read by builds before `romacs-agent--host-socket', a
                       ;; rollback to one among them.
                       "hostSocket" (romacs-agent-host-socket session)
                       ;; Last: kept over a relaunch, which writes all this anew.
                       (romacs-agent-round-fields session))))

(defun romacs-agent--before-launch (session)
  "Make SESSION ready for its supervisor's launch (`romacs-agent--launch')."
  ;; A notes-only host of it is let go: this supervisor takes the lock as
  ;; it ends, and is the one attached.
  (romacs-agent--end-notes-host session)
  ;; The process launching it attaches it: its relays lead here from the start.
  (romacs-agent-relay-claimed (romacs-agent-id session))
  (romacs-agent--set-stopped session nil))

(defun romacs-agent--run-note (session)
  "The note SESSION's supervisor journals first, where its run's records
start: the instance it is launched on, and the credentials stamp its
launch finds by its harness's driver in the directory the harness gets
\(`romacs-agent--home-stamp'): a refusal or a turn gone through in this
run is of that login (`romacs-agent--attempt-stamp').  And whether it was
resumed for a message (`romacs-agent-resume')."
  (let ((stamp (romacs-agent--home-stamp (romacs-agent-harness session) (romacs-agent-config-dir session)))
        (message (plist-get (romacs-agent-driver-state session) :for-message))
        (run (romacs-agent-lease-host-run (romacs-agent--lease session))))
    (json-serialize
     (apply #'romacs-mcp--object "type" "run" "provider" (romacs-agent-provider session)
                         "harness" (symbol-name (romacs-agent-harness session))
                         "forMessage" (if message t :false)
                         "resumeTurn" (if (and (not message) (romacs-agent-interrupted session)
                                               (romacs-agent--harness-get session :resumes-turn)) t :false)
                         ;; Its two parts: the file, and its time to the nanosecond.
                         "credentials" (if (romacs-agent--valid-stamp-p stamp) (car stamp) :null)
                         "stamp" (if (romacs-agent--valid-stamp-p stamp) (romacs-agent--time-text (cdr stamp)) :null)
                         ;; What its host is known by, and no other.
                         (and run (list "hostRun" run))))))

(defun romacs-agent--ring-launch-p (session)
  "Launch target for SESSION in `--ring' mode: log path string, t, or nil.
Returns the log path its harness's `:log-path' names (Claude, a resumed
Codex thread), t when none exists yet and it declares `:ring t' (a fresh
Codex thread), or nil for a journal.  New delegated
tasks keep a journal.  Keep the ring for one with earlier ring history."
  (unless (or (romacs-agent--per-turn-p session)
              (and (plist-get (romacs-agent-options session) :parent)
                   (or (zerop (romacs-agent-seq session))
                       (romacs-agent-events-journal-whole-p session))))
    (let ((log-fn (romacs-agent--harness-get session :log-path)))
      (or (and log-fn (funcall log-fn session))
          (and (romacs-agent--harness-get session :ring) t)))))

(defun romacs-agent--host-command (session argv input images)
  "Build `romacs-agent-host' argv for SESSION running ARGV with INPUT/IMAGES.
Uses memory-only `--ring' mode (with `--log' when known) for ring-capable
harnesses, its journal otherwise, numbered on from its last seq
\(`romacs-agent--seq-floor')."
  (let* ((host (romacs-agent--program "romacs-agent-host"))
         (ring (romacs-agent--ring-launch-p session)))
    (append (list host "--dir" (romacs-agent-dir session)
                  "--socket" (romacs-agent-host-socket session)
                  "--note" (romacs-agent--run-note session))
            (romacs-agent--seq-floor session)
            (and ring (cons "--ring" (and (stringp ring) (list "--log" ring))))
            (and input (list "--input" input))
            (and images (list "--input-images" (json-serialize (vconcat images))))
            (cons "--" argv))))

(defun romacs-agent--launch-unit (unit command environment)
  "Return non-nil if the user manager started COMMAND as UNIT in ENVIRONMENT."
  (let* ((coding-system-for-write 'utf-8-unix)
         ;; Name these before clearing the editor's environment.  The user
         ;; manager may hold any of them, one the project unsets too.
         (dropped (append (romacs-agent--dropped-variables)
                          (mapcar (lambda (entry) (car (split-string entry "="))) process-environment)))
         (process-environment environment)
         (dropped (seq-remove #'getenv (delete-dups dropped))))
    (zerop
     (apply #'call-process "systemd-run" nil nil nil
            ;; The kernel kills a tool that runs out of memory: its call
            ;; fails, and the harness and its supervisor go on.
            (append (list "--user" "--quiet" "--collect" "--property=OOMPolicy=continue" (concat "--unit=" unit)
                          "--slice=romacs-agents.slice"
                          (concat "--working-directory=" (expand-file-name default-directory)))
                    (mapcar (lambda (p) (concat "--property=" p)) romacs-agent-unit-properties)
                    (list (concat "--property=UnsetEnvironment=" (string-join dropped " ")))
                    (romacs-agent--environment-arguments)
                    (cons "--" command))))))

(defun romacs-agent--launch-environment (session)
  "The environment SESSION's supervisor gets, its project's.
Signal when the user stopped it while that was read: there was no
supervisor to stop yet, and none is to start."
  (let* ((cancelled (romacs-agent-cancelled session))
         (environment (romacs-agent--project-environment (romacs-agent--harness-environment))))
    (when (or (romacs-agent-stopped session) (and (romacs-agent-cancelled session) (not cancelled)))
      (error "Session %s was stopped before it started" (romacs-agent-title session)))
    environment))

(defun romacs-agent--spawn (session lease command environment)
  "Run COMMAND, SESSION's supervisor under LEASE, in ENVIRONMENT.
Return its user unit, or nil when it runs detached."
  (let ((tracking (romacs-agent--session-host-tracking session))
        (unit (format "romacs-agent-%s" (romacs-agent--key (romacs-agent-id session))))
        (coding-system-for-write 'utf-8-unix))
    ;; Arguments (paths, a directory) go out as UTF-8, whatever the locale:
    ;; the supervisor reads UTF-8.  The harness gets the editor's
    ;; environment but for the editor's own launch variables, and its project's.
    (if (and (memq tracking '(unit unit-or-setsid))
             (progn (romacs-agent--end-unit-stop unit t)
                    (romacs-agent--check-launch session lease)
                    (romacs-agent--launch-unit unit command environment)))
        unit
      (when (eq tracking 'unit)
        (error "Session %s is not started: no user unit could be made for its host" (romacs-agent-title session)))
      (romacs-agent--check-launch session lease)
      (let ((process-environment environment))
        (if (eq tracking 'unit-or-setsid)
            (apply #'call-process "setsid" nil 0 nil "--fork" command)
          (apply #'call-process (car command) nil 0 nil (cdr command))))
      nil)))

(defun romacs-agent--launch (session argv &optional input images)
  "Run SESSION's supervisor with harness ARGV, as a user unit when a user
manager answers, else detached.  INPUT is a file the supervisor gives the
harness as its whole stdin, and IMAGES what the journal keeps as attached
to it.  Signal once another launch, or a stop, came in one of its waits."
  (let ((lease (romacs-agent--lease session)))
    ;; A stop is asked for before the mark an earlier one left goes.
    (romacs-agent--check-launch session lease)
    (romacs-agent--before-launch session)
    (let* ((command (romacs-agent--host-command session argv input images))
           (default-directory (file-name-as-directory (romacs-agent-cwd session)))
           (environment (romacs-agent--launch-environment session))
           ;; Read before the new supervisor writes its own status.
           (last (romacs-agent--last-seq session)))
      (make-directory (file-name-directory (romacs-agent-host-socket session)) t)
      (set-file-modes (file-name-directory (romacs-agent-host-socket session)) #o700)
      (romacs-agent--check-launch session lease)
      (let ((unit (romacs-agent--spawn session lease command environment)))
        ;; Stopped only since, it has a host to stop: it is SESSION's still.
        (unless (romacs-agent--leased-p session lease) (romacs-agent--check-launch session lease))
        (setf (romacs-agent-unit session) unit)
        ;; It numbers its records from now on: notes wait for it to attach.
        (puthash (romacs-agent-id session) last romacs-agent--launched)
        (setf (romacs-agent-restored-tools session) nil)
        ;; Its host can have sent its note as soon as it ran, and be stopped:
        ;; the write below lets another turn read the one, or do the other.
        (when (romacs-agent--leased-p session lease) (romacs-agent--run-launched session t))
        (romacs-agent--manifest session argv)))))

(defun romacs-agent--launch-under (session lease argv &rest more)
  "Launch SESSION's harness on ARGV and MORE, as `romacs-agent--launch' takes
them, while LEASE is its own.  The run is awaited from then."
  (romacs-agent--check-launch session lease)
  (apply #'romacs-agent--launch session argv more)
  (when (romacs-agent--leased-p session lease) (romacs-agent--run-launched session)))

;;; Recovering from a missing working directory

(defun romacs-agent--conversation-p (session)
  "Whether SESSION's harness has a conversation to resume: one imported or
forked, one a message was sent to, or one with a non-empty segment log."
  (or (romacs-agent-imported session) (plist-get (romacs-agent-options session) :fork)
      (romacs-agent-input-seq session) (> (romacs-agent-turns session) 0)
      (and (or (romacs-agent-segments session) (romacs-agent-harness-session session))
           (progn (require 'romacs-agent-history-read)
                  (romacs-agent-history-conversation-log-p session)))))

(defun romacs-agent--rehome (session)
  "When SESSION's directory is gone, make the nearest of its parents that
exists its directory before its harness runs again: its conversation
copied where the harness looks for it from there (its driver's
:cwd-copies), or, when it cannot be, begun anew there under a new id
\(its driver's :renew); its manifest names both, the move is journaled
with the conversation it leaves, and its next message tells it
\(`romacs-agent-brief').  A worktree task must stay in its recorded directory."
  (when (romacs-agent--cwd-gone-p session)
    (romacs-agent--check-worktree-cwd session)
    (let* ((from (expand-file-name (romacs-agent-cwd session)))
           (nearest (romacs-agent--nearest-directory from #'file-directory-p))
           (to (file-truename nearest))
           ;; Where it ran, its links resolved as the harness saw them.
           (physical (expand-file-name (file-relative-name from nearest) to))
           (home (romacs-agent--home (romacs-agent-harness session) (romacs-agent-config-dir session)))
           (copies (funcall (or (romacs-agent--harness-get session :cwd-copies) #'ignore)
                            home session (delete-dups (list physical from)) to))
           (lost (and (eq copies 'lost) (romacs-agent--conversation-p session)))
           (conversation (romacs-agent--native-id session)))
      (if (not lost) (romacs-agent--copy-once (and (listp copies) copies))
        ;; Begun anew where it now runs, from its start, under a new id as a
        ;; renewal's: two conversations never share one, and it is no fork.
        (setf (romacs-agent-harness-session session)
              (funcall (or (romacs-agent--harness-get session :renew) #'ignore) session)
              (romacs-agent-options session) (romacs-agent--without (romacs-agent-options session) '(:fork)))
        (romacs-agent--manifest-put session "options" (romacs-agent--options-object (romacs-agent-options session)))
        (romacs-agent--apply-driver-state session (list :rolled-back t :resume-at nil)))
      (setf (romacs-agent-cwd session) to
            (romacs-agent-brief session)
            (romacs-agent--with-note (romacs-agent-brief session) (romacs-agent--cwd-note from to lost)))
      (romacs-agent--put-harness-session session (romacs-agent-harness-session session) "cwd" to)
      (romacs-agent--note session (romacs-mcp--object "type" "cwd" "from" from "to" to "lost" (if lost t :false)
                                                      "conversation" conversation
                                                      "anew" (if lost (or (romacs-agent-harness-session session) :null) :null)))
      (romacs-agent--changed session))))

(defun romacs-agent--permission-options (session &optional target)
  "SESSION's explicit permissions for a fork or a switch to TARGET.
Refuse a switch if either the active or return mode has no equivalent."
  (let* ((options (romacs-agent-options session))
         (from (plist-get options :plan-from))
         (mode (or (plist-get options :mode) from))
         (modes (and target (plist-get (romacs-agent--driver-of target) :modes))))
    (cl-flet ((translate (value)
                (if (not target) value
                  (or (when-let* ((kind (romacs-agent-mode-kind-of (romacs-agent-harness session) value)))
                        (car (cl-find kind modes :key (lambda (entry) (plist-get (cdr entry) :kind)))))
                      (user-error "%s has no equivalent for %s mode %s" target (romacs-agent-harness session) value)))))
      (append (and mode (list :mode (translate mode)))
              (and (plist-get options :plan) (list :plan t))
              (and from (list :plan-from (translate from)))))))

;;; Relaunch, resume and continuation

(defun romacs-agent--relaunch (session &optional before message)
  "Run SESSION's harness anew, its conversation where its journal now has
it (a rollback's, a renewal's): stopped first when it runs.  BEFORE, when
given, runs just before resume.  MESSAGE is as in `romacs-agent-resume'."
  (unless (romacs-agent-cancelled session)
    (let ((token (list message)))
      (puthash session token romacs-agent--relaunching)
      (let ((gone (romacs-agent--relaunch-gone-p session)))
        (when (eq token (gethash session romacs-agent--relaunching))
          (if gone (romacs-agent--resume-relaunch session token before)
            (setf (romacs-agent-driver-state session) (plist-put (romacs-agent-driver-state session) :relaunching t))
            (condition-case err
                (romacs-agent--stop-then
                 session (lambda () (romacs-agent--resume-when-gone session romacs-agent--exit-tries before token)))
              (error (when (eq token (gethash session romacs-agent--relaunching))
                       (remhash session romacs-agent--relaunching)
                       (romacs-agent--not-stopped session))
                     (signal (car err) (cdr err))))))))))

(defun romacs-agent--resume-relaunch (session token before)
  "Resume SESSION if TOKEN still owns the relaunch after BEFORE.
TOKEN holds the message flag for the resume."
  (when (eq token (gethash session romacs-agent--relaunching))
    (when (and before (not (romacs-agent-cancelled session))) (funcall before))
    (when (eq token (gethash session romacs-agent--relaunching))
      (remhash session romacs-agent--relaunching)
      (unless (romacs-agent-cancelled session) (romacs-agent-resume session (car-safe token))))))

(defun romacs-agent--not-stopped (session)
  "SESSION's old run did not stop for its relaunch: held still, so nothing
goes to the conversation it left; a stop and a resume go on."
  (romacs-agent--raise session (list :type 'error :text "Its harness did not stop for the relaunch: stop it, then resume it")))

(defun romacs-agent--resume-when-gone (session tries &optional before token)
  "Resume SESSION once its stopped run is gone (`romacs-agent--when-gone'),
looking again for TRIES tenths of a second while TOKEN is current.
BEFORE as `romacs-agent--relaunch'.
Not once it was resumed meanwhile, nor cancelled: nothing runs then.  A
settled one goes on, as a message to it does."
  (unless token (setq token (gethash session romacs-agent--relaunching)))
  (romacs-agent--when-gone
   session tries
   (lambda ()
     (and token (eq token (gethash session romacs-agent--relaunching))
          (or (not (romacs-agent-cancelled session))
              (progn (remhash session romacs-agent--relaunching) nil))))
   (lambda ()
     (condition-case err (romacs-agent--resume-relaunch session token before)
       (user-error
        (unless (gethash session romacs-agent--relaunching)
          (romacs-agent--apply-driver-state session '(:relaunching nil)))
        (romacs-agent--raise session (list :type 'error :text (error-message-string err))))))
   (lambda ()
     (when (eq token (gethash session romacs-agent--relaunching))
       (remhash session romacs-agent--relaunching)
       (romacs-agent--not-stopped session)))))

(defun romacs-agent--fork-note (source after)
  "The note saying a fork goes on from SOURCE as it stands now; AFTER is
the seq of SOURCE's the fork's last such note took it to, 0 for none."
  (romacs-mcp--object "type" "fork" "from" (romacs-agent-id source) "title" (romacs-agent-title source)
                      "seq" (romacs-agent-seq source) "turns" (romacs-agent-turns source) "after" after))

(defun romacs-agent--drop-held-forks (session)
  "Let go of SESSION's held fork notes: none was written, and the one
queued now says how far the fork goes."
  (let* ((id (romacs-agent-id session))
         (rest (cl-remove-if (lambda (note) (equal (gethash "type" note) "fork"))
                             (gethash id romacs-agent--held-notes))))
    (if rest (puthash id rest romacs-agent--held-notes) (remhash id romacs-agent--held-notes))))

(defun romacs-agent--fork-reach (session)
  "How far SESSION's fork goes, as (FROM SEQ AFTER): its source's id FROM,
the seq of FROM's its newest fork note takes it to, and AFTER, the seq
its last note written took it to.  A note still held was never written:
it is the newest, and keeps its own AFTER; else the one journaled
\(:forked) is."
  (if-let* ((held (cl-find "fork" (gethash (romacs-agent-id session) romacs-agent--held-notes)
                           :key (lambda (note) (gethash "type" note)) :test #'equal :from-end t)))
      (list (gethash "from" held) (gethash "seq" held) (gethash "after" held))
    (when-let* ((forked (plist-get (romacs-agent-options session) :forked)))
      (list (car forked) (cadr forked) (cadr forked)))))

(defun romacs-agent--refork (session &optional validate)
  "SESSION's next run forks its source again: when the source went on since
SESSION's newest fork note (`romacs-agent--fork-reach'), a new one says
how far the fork now goes.  What its last supervisor journaled is folded
first (`romacs-agent--fold-unseen'): a fork note it wrote is SESSION's
last, never one to write again, and a first message it wrote ends the
forking; one still held was never written and the new one takes its place.
Call VALIDATE on the source after launch checks, as it may have started work."
  (when-let* ((forking (romacs-agent--harness-get session :forks))
              ((plist-get (romacs-agent-options session) :fork))
              ((progn (romacs-agent--fold-unseen session) t))
              ((funcall forking session))
              (reach (romacs-agent--fork-reach session))
              (source (or (romacs-agent-get (car reach))
                          (and validate (user-error "The fork source is no longer available")))))
    (when validate
      (funcall validate source)
      (unless (and (eq (romacs-agent-harness source) (romacs-agent-harness session))
                   (equal (romacs-agent-config-dir source) (romacs-agent-config-dir session))
                   (equal (romacs-agent--native-id source) (plist-get (romacs-agent-options session) :fork)))
        (user-error "The fork source changed conversations during login")))
    (when (> (romacs-agent-seq source) (cadr reach))
      (romacs-agent--drop-held-forks session)
      (romacs-agent--note session (romacs-agent--fork-note source (nth 2 reach))))))

(defun romacs-agent--continuation (session)
  "Choose how SESSION can continue, without starting or attaching it."
  (cond ((romacs-agent--per-turn-p session) 'turn)
        ((process-live-p (romacs-agent-connection session)) 'attached)
        ((eq (plist-get (romacs-agent-pending-selection session) :state) 'restarting) 'restart)
        ((gethash (romacs-agent-id session) romacs-agent--note-hosts) 'resume)
        ((when-let* ((socket (romacs-agent-host-socket session))) (file-exists-p socket)) 'attach)
        (t 'resume)))

(defun romacs-agent--check-continuation (session)
  "Check SESSION's continuation prerequisites without changing the session."
  (unless (eq (romacs-agent-state session) 'starting)
    (pcase (romacs-agent--continuation session)
      ('turn (romacs-agent--check-session-config session))
      ('attached (unless (romacs-agent-stopped session)
                   (romacs-agent--check-message-run session t))
                 (when (and (romacs-agent--cwd-gone-p session) (not (romacs-agent--live-message-turn-p session)))
                   (romacs-agent--check-resume session)))
      ('restart (romacs-agent--check-message-worktree session))
      ('attach (if (romacs-agent--listening-p (romacs-agent-host-socket session))
                   (romacs-agent--check-message-worktree session)
                 (romacs-agent--check-resume session)))
      ('resume (romacs-agent--check-resume session)))))

(defun romacs-agent--continue (session &optional message)
  "SESSION, going on: attached to its supervisor when one runs, else
resumed, for a MESSAGE when non-nil (`romacs-agent-resume'); a per-turn
harness goes on with its next message.  One a worker folds still goes on
once it is folded."
  (when message (romacs-agent--check-message-worktree session))
  (pcase (romacs-agent--continuation session)
    ('attached (when (and message (romacs-agent--records-ended-p session t))
                 (romacs-agent--check-resume session)
                 (romacs-agent--relaunch session nil t)))
    ;; A stopped supervisor leaves its socket behind.
    ('attach (let ((lease (romacs-agent--lease session)))
               ;; Launched as its host was looked for, it goes on by that.
               (unless (or (processp (romacs-agent--attach session 0)) (romacs-agent--preparing-p session)
                           (not (romacs-agent--leased-p session lease)))
                 (romacs-agent-resume session message))))
    ('resume (romacs-agent-resume session message)))
  session)

(defun romacs-agent--unsupervised-state (session)
  "The state SESSION reads with no supervisor to attach to, its records'
state given: nil when that stands (`ended', or `idle' between a per-turn
harness's runs); else ended if stopped here (`romacs-agent--ended-state'),
detached if a supervisor ever ran it or its harness runs per turn, and
unstarted if none did."
  (let ((state (romacs-agent-state session)) (per-turn (romacs-agent--per-turn-p session)))
    (unless (or (eq state 'ended) (and per-turn (eq state 'idle)))
      (cond ((romacs-agent-stopped session) (romacs-agent--ended-state session))
            ((or per-turn (romacs-agent--recorded-p session)) 'detached)
            (t 'unstarted)))))

(defconst romacs-agent--cut-note
  "Romacs: your process ended in the middle of your last turn. The message below came since. Read it first, then go on with that turn's work unless it says otherwise.\n\n"
  "What a harness resumed for a message reads before it, its turn cut.")

(defun romacs-agent-resume (session &optional message)
  "Run SESSION's harness again on its conversation, after it ended, in the
configuration directory its instance had when it started: the harness
keeps the conversation there.  MESSAGE, non-nil, says it is resumed for a
message about to go: a turn its end cut is over, and the message is the
first it reads.  Else it takes that turn up again, where it can."
  (unless (or (romacs-agent--checking-p session) (gethash (romacs-agent-id session) romacs-agent--resuming))
    (when (process-live-p (romacs-agent-connection session))
      (user-error "Session %s is still attached" (romacs-agent-title session)))
    (cond ((not (romacs-agent--per-turn-p session))
           (romacs-agent--resume-now session (or message (romacs-agent--message-resume-p session))))
          ((and (eq (romacs-agent-state session) 'unstarted) (romacs-agent-queue session))
           (when romacs-agent--apply-armed-function (funcall romacs-agent--apply-armed-function session))
           (funcall romacs-agent--dispatch-turn-function session))
          (t (user-error "Session %s continues with its next message" (romacs-agent-title session))))))

(defun romacs-agent--message-resume-p (session)
  "Whether SESSION's last resume was for a message, which waits still: its
launch failed, and the next is for that message too."
  (let ((state (romacs-agent-driver-state session)))
    (and (romacs-agent-queue session) (plist-get state :for-message) (not (plist-get state :run)))))

(defun romacs-agent--resume-brief (session message)
  "What SESSION, resumed for MESSAGE, is told before its next message: that
its turn was cut, unless it was stopped here, which was meant to leave
that turn, or a /compact waits, which goes with no word before it."
  (let ((brief (romacs-agent-brief session)))
    (cond ((not message)
           (romacs-agent--without brief '(:cut)))
          ((and (not (romacs-agent-stopped session))
                ;; Known here, or by its last supervisor's word alone.
                (or (> (or (romacs-agent-input-seq session) 0) (romacs-agent-completed-seq session))
                    (romacs-agent--cut-turn session))
                (cl-notany (lambda (item)
                             (romacs-agent--compact-command-p (romacs-agent-item-text item) (romacs-agent-item-own item)
                                                              (romacs-agent-item-messages item)))
                           (romacs-agent-queue session)))
           (plist-put (copy-sequence brief) :cut romacs-agent--cut-note))
          (t brief))))

(defvar romacs-agent--resume-target-function nil
  "Function of a renewing session to apply its journaled harness before launch.")

(defun romacs-agent--rearm-switch (session)
  "Leave SESSION's choice for its next harness, retiring the old restart."
  (let ((switch (romacs-agent-pending-selection session)))
    (when (eq (plist-get switch :state) 'restarting)
      (setf (romacs-agent-pending-selection session)
            (append '(:state armed) (romacs-agent--without switch '(:state :stopped :restart :awaiting :waiting)))))))

(defun romacs-agent--resume-now (session message)
  "Resume SESSION for MESSAGE (`romacs-agent-resume'), its launch once it
is moved."
  (romacs-agent--begin-run session (lambda () (romacs-agent--resume-run session message))))

(defun romacs-agent--resume-run (session message)
  "Make SESSION ready to run again for MESSAGE, and launch it."
  (let ((lease (romacs-agent--lease session)))
    (when romacs-agent--apply-armed-function (funcall romacs-agent--apply-armed-function session))
    (when (and (romacs-agent-renewing session) romacs-agent--resume-target-function)
      (funcall romacs-agent--resume-target-function session))
    (romacs-agent--check-resume session)
    (romacs-agent--check-launch session lease)
    (romacs-agent--relaunch-over session)
    (romacs-agent--rearm-switch session)
    (romacs-agent--rehome session)
    ;; Fold the old journal before deriving the brief.  With login checks
    ;; only the validated source may advance the fork after they pass.
    (if (and (plist-get (romacs-agent-options session) :fork)
             romacs-agent-before-launch-functions (romacs-agent--launch-checks))
        (romacs-agent--fold-unseen session)
      (romacs-agent--refork session))
    (let ((brief (romacs-agent--resume-brief session message)))
      (romacs-agent--check-launch session lease)
      ;; A lost host may have left no exit record before this reset.
      (when (romacs-agent--run-cut-p session)
        (setf (romacs-agent-interrupted session) t))
      (setf (romacs-agent-brief session) brief))
    ;; What its last run and launch waited for is over with them.
    (romacs-agent--attempt-over session)
    (romacs-agent--clear-approvals session)
    (romacs-agent--set-run-state session 'starting)
    (setf (romacs-agent-driver-state session)
          (apply #'romacs-agent--driver-anew session (and message '(:for-message t)))
          (romacs-agent-startup-pending session) nil)
    (romacs-agent--changed session)
    ;; An observer of that can have launched it itself.
    (when (romacs-agent--leased-p session lease) (romacs-agent--resume-launch session lease message))))

(defun romacs-agent--resume-launch (session lease message)
  "Launch SESSION, resumed under LEASE for MESSAGE, once it is moved."
  ;; A launch that fails, is quit or never runs ends it failed
  ;; (`romacs-agent--launch-attempt').
  (romacs-agent--set-resuming session t)
  (romacs-agent--launch-attempt
   session
   (lambda ()
     (romacs-agent--set-resuming session nil)
     (romacs-agent--read-on-from-seen session)
     ;; The checks may have set credentials in the environment.
     (let ((process-environment (append (unless message (romacs-agent--harness-get session :resume-environment))
                                        process-environment)))
       ;; A conversation that never began (its first run never started) is
       ;; begun, under its own id: there is none to resume.
       (romacs-agent--launch-under
        session lease (romacs-agent--argv session (romacs-agent--conversation-p session))))
     ;; What waited goes once it is ready: after a turn its harness's end
     ;; cut, when it takes that up (`romacs-agent--may-write-p').
     (when (romacs-agent--leased-p session lease) (romacs-agent--attach session romacs-agent--launch-tries)))))

(setq romacs-agent--resume-function #'romacs-agent-resume)

(provide 'romacs-agent-launch)
;;; romacs-agent-launch.el ends here
