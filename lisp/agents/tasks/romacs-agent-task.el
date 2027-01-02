;;; romacs-agent-task.el --- Find and message an existing task  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Task status, replies and watches all resolve an existing session and
;; use the same ownership and delivery rules. Delegation creates tasks,
;; and romacs-agent-tools.el registers their MCP commands.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-link)
(require 'romacs-agent-summary)
(require 'romacs-agent-index)
(require 'romacs-agent-queue)
(require 'romacs-agent-events)
(require 'romacs-agent-sent)
(require 'romacs-agent-issues)
(require 'romacs-agent-task-read)
(require 'romacs-agent-wake)
(require 'romacs-agent-colleagues)

(defun romacs-agent-tools--running-next (summary)
  "What a caller is told to do about the task SUMMARY says, still running."
  (pcase (romacs-agent-summary-wake-rule summary)
    ("none" "It will not wake you: read its result with romacs_task_status when you need it.")
    ("failure" "Only its failure wakes you. Continue independent work or end your turn. Do not poll.")
    ("all" "You are woken once every task you delegated with wake all has ended. Continue independent work or end your turn. Do not poll.")
    (_ "Its end wakes you with its result. Continue independent work or end your turn. Do not poll.")))

(defun romacs-agent-tools--task (summary &optional brief)
  "The session SUMMARY says (`romacs-agent-summary') as a task record, with
what it does now (`romacs-agent-task-read-progress') and had of its parent's
messages (`romacs-agent-task-read-messages'); one still running says what to
do next, and one whose plan offer waits on its user says so (planOffered).
Its turns are null while not counted (`romacs-agent-tools--count-turns').
With BRIEF, its workers are left out."
  (let* ((null (lambda (v) (or v :null)))
         (status (romacs-agent-tools--status summary))
         (task (romacs-mcp--object
                "taskId" (romacs-agent-summary-id summary) "status" status
                "link" (concat "agent:" (romacs-agent-summary-id summary))
                "state" (symbol-name (romacs-agent-summary-state summary)) "title" (romacs-agent-summary-title summary)
                "objective" (funcall null (romacs-agent-summary-objective summary))
                "provider" (romacs-agent-summary-provider summary)
                "harness" (symbol-name (romacs-agent-summary-harness summary))
                "model" (funcall null (or (romacs-agent-summary-model summary)
                                          (romacs-agent-summary-requested-model summary)))
                "role" (funcall null (romacs-agent-summary-role summary))
                "parent" (funcall null (romacs-agent-summary-parent summary))
                "turns" (if (romacs-agent-summary-turns-uncounted summary) :null
                          (romacs-agent-summary-turns summary))
                "result" (funcall null (romacs-agent-summary-reply summary))
                "cost" (funcall null (romacs-agent-summary-cost summary))
                "cwd" (funcall null (romacs-agent-summary-cwd summary))
                "conversation" (romacs-agent-summary-conversation summary)
                "worktree" (funcall null (romacs-agent-summary-worktree summary))
                "branch" (funcall null (romacs-agent-summary-branch summary))
                "pendingApproval" (if (> (romacs-agent-summary-waiting-count summary) 0) t :false)
                "limit" (romacs-agent-tools--limit-object summary)
                "waitingOn" (romacs-agent-tools--waiting-on summary status)
                "next" (if (romacs-agent-tools--goes-by-itself-p summary status)
                           (romacs-agent-tools--running-next summary)
                         :null))))
    (when (romacs-agent-summary-plan-offer-waits summary) (puthash "planOffered" t task))
    (when-let* ((reason (romacs-agent-summary-failure-reason summary)))
      (puthash "failureReason" reason task))
    (dolist (more (list (romacs-agent-task-read-progress summary brief) (romacs-agent-task-read-messages summary)))
      (maphash (lambda (key value) (puthash key value task)) more))
    task))

(defun romacs-agent-tools--omit-result (task)
  "Keep only the length of TASK's result, including when repeated in limit."
  (let ((result (gethash "result" task)))
    (puthash "resultChars" (if (stringp result) (length result) 0) task))
  (remhash "result" task)
  (when (hash-table-p (gethash "limit" task)) (remhash "text" (gethash "limit" task)))
  task)

(defun romacs-agent-tools--status-page (task arguments)
  (let* ((result (gethash "result" task))
         (start (romacs-agent-task-read--int arguments "resultOffset" 0 0 most-positive-fixnum))
         (id (and (> start 0) (stringp result) (secure-hash 'sha256 result))))
    (when (and (> start 0) (not (and id (equal id (gethash "resultId" arguments)))))
      (user-error "Result changed or missing resultId. Read from the start"))
    (cond ((eq :false (gethash "result" arguments)) (romacs-agent-tools--omit-result task))
          ((not (stringp result)) task)
          (t
           (let* ((end (length result))
                  (start (min start end)))
             (romacs-agent-page-fit
              (min romacs-mcp--output-limit (- end start))
              (lambda (n)
                (when (or (> start 0) (< n end))
                  (romacs-agent-tools--omit-result task)
                  (puthash "resultId" (or id (setq id (secure-hash 'sha256 result))) task)
                  (puthash "resultChars" end task)
                  (puthash "result" (substring result start (+ start n)) task)
                  (puthash "nextResultOffset" (if (< (+ start n) end) (+ start n) :null) task))
                task)))))))

(defun romacs-agent-tools--status-of (arguments)
  "romacs_task_status's answer to ARGUMENTS: the whole record of task
taskId (`romacs-agent-tools--task'), with sentMessages, what became of
the caller's messages to it (`romacs-agent-sent-messages'), and what it
changes and shares with the caller (`romacs-agent-colleagues-describe')."
  (romacs-mcp-check-instance arguments)
  (let ((caller (romacs-agent-tools--caller)) (id (romacs-agent-tools--resolve (gethash "taskId" arguments))))
    (romacs-agent-tools--count-turns id)
    (romacs-agent-tools--told id
                              (lambda (id)
                                ;; Both read after the lookup and the count, which may wait.
                                (let* ((mine (and-let* ((caller) (own (romacs-agent-summary caller)))
                                               (romacs-agent-summary-messages own)))
                                       (summary (romacs-agent-summary id)) (task (romacs-agent-tools--task summary))
                                       (sent (romacs-agent-sent-messages id (romacs-agent-summary-messages summary) caller mine)))
                                  ;; Numbered from a turn not known yet.
                                  (when (eq (gethash "turns" task) :null)
                                    (seq-doseq (row sent) (puthash "turn" :null row)))
                                  (puthash "sentMessages" sent task)
                                  (romacs-agent-colleagues-describe task id caller)
                                  (romacs-agent-tools--status-page task arguments))))))

(defconst romacs-agent-tools--ack-keys
  '("taskId" "link" "status" "state" "title" "provider" "harness" "model" "worktree" "branch" "limit" "failureReason"
    "waitingOn" "next" "planOffered" "lastMessageRead" "unreadMessages" "queued")
  "The fields of a task's record (`romacs-agent-tools--task') an action on
it answers with: what its caller acts on next.")

(defun romacs-agent-tools--ack (session &optional result)
  "SESSION's task record as an action on it answers (a message, a reply,
a delegation, a switch, a renewal, a cancel), from its summary as the
action left it: `romacs-agent-tools--ack-keys' and resultChars, its last
result's length, never that result again (it would repeat into the
caller's context each time).  RESULT, a result the caller has not had
yet, goes with it when given.  The whole record is romacs_task_status's."
  (let* ((summary (romacs-agent-summary (romacs-agent-id session)))
         (task (romacs-agent-tools--task summary t)) (ack (romacs-mcp--object)))
    (dolist (key romacs-agent-tools--ack-keys)
      (when-let* ((value (gethash key task))) (puthash key value ack)))
    ;; A limit's text is the turn's reply: its result again.
    (when (hash-table-p (gethash "limit" ack)) (remhash "text" (gethash "limit" ack)))
    (puthash "resultChars" (length (or (romacs-agent-summary-reply summary) "")) ack)
    (when result (puthash "result" result ack))
    ack))

(defun romacs-agent-tools--listed-p (summary caller all)
  "Whether the task SUMMARY says is listed for CALLER, including other
delegated tasks with ALL."
  (let ((parent (romacs-agent-summary-parent summary)))
    (or (equal parent caller) (and all parent))))

(defun romacs-agent-tools--visible-prefix (prefix caller)
  "Return stored ids with PREFIX that CALLER can see in the full task list."
  (when (>= (length prefix) 8)
    (cl-remove-if-not
     (lambda (id)
       (when-let* ((summary (romacs-agent-summary id)))
         (romacs-agent-tools--listed-p summary caller t)))
     (romacs-agent-index-prefixed-ids prefix))))

(defun romacs-agent-tools--ask-owner (id)
  "Load session ID if known; t when found."
  (and (romacs-agent-get id) t))

(defun romacs-agent-tools--resolve (id)
  "The id of the task named by ID, exact or a unique prefix the caller
sees, asked of its owner (`romacs-agent-tools--ask-owner').  A
`user-error' when none is, or ID names several."
  (let* ((exact (romacs-link-path "agent" id))
         (name (or exact id)))
    (cond
     ((romacs-agent-tools--ask-owner name) name)
     (exact (user-error "No task %s" exact))
     (t
      (let ((matches (romacs-agent-tools--visible-prefix id (romacs-agent-tools--caller))))
        (when (cdr matches)
          (user-error "Ambiguous task id %s. Use one of these full ids: %s"
                      id (string-join matches ", ")))
        (or (and matches (romacs-agent-tools--ask-owner (car matches)) (car matches))
            (user-error "No task %s. Call romacs_task_list for task ids." id)))))))

(declare-function romacs--journal-turn-count "crates/romacs-vm/src/prims/agent_log.rs" (path upto))

(defun romacs-agent-tools--turns-kept (session upto)
  "The turns SESSION's records on disk saw end up to seq UPTO, or nil when
they cannot be told now, or ever (no journal, nor its host's count): the
turn ends in its journal, and an old chat's in SQLite before its
journal's (`romacs-agent-events-seam'), or, its journal a copy of some of
them, whichever are more.  The journal is counted last, and the caller's
turn waits for it."
  (let* ((journal (expand-file-name "journal.jsonl" (romacs-agent-dir session)))
         (seam (romacs-agent-events-seam session))
         (in-sqlite (cond ((null seam) 0)
                          ((eql (cdr seam) 0) (romacs-agent-events-turns session (car seam) upto))
                          (t (romacs-agent-events-turns session))))
         (in-journal (cond ((null in-sqlite) nil)
                           ((file-exists-p journal) (romacs--journal-turn-count journal upto))
                           ((or seam (when-let* ((status (romacs-agent--read-status session)))
                                       (integerp (gethash "turns" status))))
                            0))))
    (when in-journal
      (if (eql (cdr seam) 0) (+ in-journal in-sqlite) (max in-journal in-sqlite)))))

(defun romacs-agent-tools--count-turns (id)
  "Count session ID's turns when it loaded from its records' tail
\(`romacs-agent--turns-partial').  Whoever shows them asks: a long
journal's count is waited for.  One that fails, or is quit, leaves them
unknown, and is made again when next asked.  A session whose tail held no
record has folded none: its whole journal is counted, till it folds one
\(`romacs-agent--record')."
  (when-let* ((session (romacs-agent-get id))
              ((gethash session romacs-agent--turns-partial))
              (before (romacs-agent-turns session))
              (seq (romacs-agent-seq session))
              (count (condition-case err
                         ;; What it folds later it counts as it folds it, in
                         ;; the journal by now or not.
                         (romacs-agent-tools--turns-kept session (if (zerop seq) most-positive-fixnum seq))
                       (error (message "romacs-agent: cannot count the turns of %s: %s" id (error-message-string err))
                              nil)))
              ;; Its first record folded meanwhile: COUNT may hold it too.
              ((or (> seq 0) (zerop (romacs-agent-seq session))))
              ;; Another count, or a host's, may have come meanwhile.
              ((gethash session romacs-agent--turns-partial)))
    ;; Those folded meanwhile are not in COUNT.
    (romacs-agent--turns-counted session (+ (max count before) (- (romacs-agent-turns session) before)))))

(defun romacs-agent-tools--told (id answer)
  "Return ANSWER applied to ID after ensuring session ID is loaded."
  (romacs-agent-tools--ask-owner id)
  (funcall answer id))

(defun romacs-agent-tools--known (id)
  "Return the task with exact ID or a unique visible prefix matching ID
\(`romacs-agent-tools--resolve'), to act on."
  (romacs-agent-get (romacs-agent-tools--resolve id)))

;;; Message delivery and replies

(defun romacs-agent-tools--cannot-receive (id)
  "Why session ID cannot go on with a message as it is set up now, or nil
when it can: its own check (`romacs-agent--check-continuation'), asked of
it by id, as what it looks at (its supervisor's socket, its directories)
is no fact its summary keeps."
  (condition-case err
      (progn (romacs-agent--check-continuation (or (romacs-agent-get id) (user-error "No session %s" id)))
             nil)
    (user-error (error-message-string err))))

(defun romacs-agent-tools--not-receiving (summary)
  "Why the session SUMMARY says (`romacs-agent-summary') cannot take a
queued message on its current setup, or nil when it can: cancelled; one
starting can (no continuation is checked then, as
`romacs-agent--check-continuation' says); else as its owner says
\(`romacs-agent-tools--cannot-receive')."
  (cond ((romacs-agent-summary-cancelled summary) "it was cancelled")
        ((eq (romacs-agent-summary-state summary) 'starting) nil)
        (t (romacs-agent-tools--cannot-receive (romacs-agent-summary-id summary)))))

(defun romacs-agent-tools--reply-route (sender target)
  "Give SENDER, the calling session, a reply route to the session the
summary TARGET says when a message it received from it permits it."
  (when-let* ((message (and sender target
                            (cl-find (romacs-agent-summary-id target) (romacs-agent-received sender) :test #'equal
                                     :key (lambda (item) (plist-get (plist-get item :from) :session)))))
              ((not (romacs-agent-tools--not-receiving target))))
    (format "Use romacs_task_reply with messageId %s." (plist-get message :id))))

(defun romacs-agent-tools--owner-route (parent caller)
  "Tell CALLER how to ask the task owner PARENT, or the user: the owner,
asked for by id (`romacs-agent-tools--ask-owner'), and the caller as a
sender, read from their summaries.  When the owner cannot take a
message, why."
  (let* ((owner (and (romacs-agent-tools--ask-owner parent) (romacs-agent-summary parent)))
         (sender (and caller (romacs-agent-summary caller)))
         (why (and owner (eq (romacs-agent-tools--send-route owner caller sender) 'send)
                   (or (romacs-agent-tools--not-receiving owner) 'none))))
    (cond ((eq why 'none) "Please ask that session with romacs_task_send.")
          ;; Its own messages received: the caller's record.
          ((romacs-agent-tools--reply-route (and caller (romacs-agent-get caller)) owner))
          (why (format "It cannot take a message now (%s). Please ask the user to arrange it."
                       (string-trim-right why "[ \t\n.]+")))
          (t "Please ask the user to arrange it."))))

(defun romacs-agent-tools--own (session caller what)
  "SESSION, when CALLER delegated it (a caller that is no agent session
owns the sessions none delegated); else a `user-error' saying who may do WHAT."
  (let ((parent (plist-get (romacs-agent-options session) :parent)))
    (unless (equal parent caller)
      (if parent
          (user-error "Task %s belongs to session %s, and among agents only the session that delegated it may %s. %s"
                      (romacs-agent-id session) parent what (romacs-agent-tools--owner-route parent caller))
        (user-error "Session %s is a root session. Ask the user to %s."
                    (romacs-agent-id session) what)))
    session))

(defun romacs-agent-tools--check-message-target (session)
  "Refuse to send to a cancelled SESSION."
  (when (romacs-agent-cancelled session)
    (user-error "Task %s (%s) was cancelled" (romacs-agent-id session) (romacs-agent-title session))))

(defvar romacs-agent-tools--replacing nil
  "The session a `replace' admits into, its messages held meanwhile.")

(defun romacs-agent-tools--replacing-p (session)
  "Whether a `replace' holds SESSION's messages (`romacs-agent-hold-functions')."
  (eq session romacs-agent-tools--replacing))

(add-hook 'romacs-agent-hold-functions #'romacs-agent-tools--replacing-p)

(defun romacs-agent-tools--next-message (child text delivery valid messages replaced admit)
  "Queue TEXT for CHILD's next turn and return its item.
Hold REPLACED until admission succeeds, then retire those items before
dispatch.  DELIVERY is the expected route, ADMIT, VALID and MESSAGES as in
`romacs-agent-tools--tell'."
  (let (item)
    (let ((romacs-agent-tools--replacing (if replaced child romacs-agent-tools--replacing)))
      ;; Attaching a starting child again would take its supervisor.
      (unless (eq (romacs-agent-state child) 'starting) (romacs-agent--continue child t))
      (when (eq delivery 'queued) (romacs-agent-issues-told child))
      (when (and admit (not (funcall admit))) (user-error "Message cancelled during resume"))
      (setq item (romacs-agent-send-later child text nil nil valid messages))
      (dolist (old replaced)
        (romacs-agent-sent-record child old 'superseded)
        (romacs-agent--dequeue child old)))
    (when replaced
      (condition-case err (romacs-agent--dispatch child)
        (error
         (unless (memq item (romacs-agent-queue child)) (signal (car err) (cdr err)))
         (romacs-agent--raise child (list :type 'error :text (error-message-string err))))))
    item))

(defun romacs-agent-tools--tell (child text &optional mode valid messages replaced admit explain)
  "Send TEXT to CHILD and report what happened to its queue item.
MODE `auto' starts an idle task, steers a running steerable turn, else
queues; `steer' asks to write into the running turn, `interrupt' cuts it
short, `replace' supersedes REPLACED, otherwise send as the next turn.
VALID, when given, is asked before a waiting message goes.  Nil drops
it.  ADMIT, when given, checks ownership after resuming for a next
turn.  EXPLAIN, when given, receives the reason an interrupt waits.
MESSAGES records its senders (`romacs-agent--input').
Return `sent' or `steered' for a write, `interrupting' or `queued' if
waiting, `discarded' if dropped, and nil for empty text."
  (romacs-agent-tools--check-message-target child)
  (unless (string-empty-p (string-trim text))
    (let* ((state (romacs-agent-state child))
           (delivery (romacs-agent-tools--delivery child mode messages))
           (item (pcase delivery
                   ('steered (romacs-agent-send child text nil valid nil messages))
                   ('interrupting (romacs-agent-send-later child text t nil valid messages))
                   (_ (romacs-agent-tools--next-message child text delivery valid messages replaced admit)))))
      (cond ((eq (romacs-agent-item-held item) 'written) (if (eq delivery 'steered) 'steered 'sent))
            ((not (memq item (romacs-agent-queue child))) 'discarded)
            ((eq delivery 'interrupting)
             (condition-case err (progn (romacs-agent-interrupt child) 'interrupting)
               (user-error
                (when explain (funcall explain (error-message-string err)))
                'queued)))
            (t
             (when (and explain (eq mode 'interrupt))
               (funcall explain (pcase state
                                  ('detached "Session is reconnecting and could not be interrupted yet")
                                  ('starting "Session is starting")
                                  (_ "No active turn to interrupt"))))
             'queued)))))

(defun romacs-agent-tools--auto-steer-p (child &optional messages)
  "Whether an automatic send with MESSAGES can steer CHILD's running turn now."
  (let ((state (romacs-agent-driver-state child)))
    (and (eq (romacs-agent-state child) 'running)
         (not (romacs-agent--per-turn-p child))
         (romacs-agent--open-p child nil)
         (romacs-agent--steerable-p child)
         (zerop (hash-table-count (romacs-agent-approvals child)))
         (not (plist-get state :compaction))
         (not (plist-get state :compact-turn))
         (not (eql (plist-get state :stopping-turn) (romacs-agent-turns child)))
         (not (romacs-agent--cwd-gone-p child))
         (not (and (consp messages)
                   (romacs-agent-tools--same-sender-waiting-p
                    child (plist-get (plist-get (car messages) :from) :session)))))))

(defun romacs-agent-tools--delivery (child mode &optional messages)
  "Choose how to try MODE for CHILD with MESSAGES.
Only dispatch decides what goes."
  (let ((busy (memq (romacs-agent-state child) '(running waiting-approval))))
    (cond ((and (eq mode 'auto) (romacs-agent-tools--auto-steer-p child messages)) 'steered)
          ((and busy (eq mode 'steer) (not (romacs-agent--per-turn-p child))) 'steered)
          ((and busy (eq mode 'interrupt)) 'interrupting)
          ((or busy (eq (romacs-agent-state child) 'starting)) 'queued)
          (t 'sent))))

(defun romacs-agent-tools--send-route (target caller sender)
  "Whether CALLER may send to the session the summary TARGET says, needs a
reply, or needs its owner.  SENDER is the calling session's summary, if
known."
  (let ((parent (romacs-agent-summary-parent target))
        (sender-parent (and sender (romacs-agent-summary-parent sender)))
        (id (romacs-agent-summary-id target)))
    (cond ((and caller (or (null parent) (equal id sender-parent))) 'reply)
          ((or (equal parent caller)
               (and parent sender (not (equal caller id)) (equal parent sender-parent)))
           'send)
          (t 'owner))))

(defcustom romacs-agent-contact t
  "Whether an agent may message an independent session unasked.
Non-nil: a session no other delegated may write to any other such, to
settle who lands first or who owns shared work.  What it says is input
there, never the user's word.  Nil: only to the session your message's
last line names, as /contact ID, once."
  :type 'boolean :group 'romacs-agent)

(defun romacs-agent-tools--contact-p (sender task)
  "Whether `romacs-agent-contact' lets SENDER write to TASK: both are
independent sessions."
  (and romacs-agent-contact sender (not (eq sender task))
       (not (plist-get (romacs-agent-options sender) :parent))
       (not (plist-get (romacs-agent-options task) :parent))))

(defun romacs-agent-tools--take-contact (sender task arguments)
  "Consume SENDER's permission for one introduction to TASK by ARGUMENTS.
Claim it before delivery can wait or let another call through."
  (when-let* ((sender)
              (grant (gethash sender romacs-agent--contacts))
              ((equal (cdr grant) (gethash "taskId" arguments)))
              ((equal (cdr grant) (romacs-agent-id task)))
              ((eq (romacs-agent-state sender) 'running))
              ((romacs-agent--live-p sender))
              ((romacs-agent--goes-on-p sender))
              ((not (plist-get (romacs-agent-options sender) :parent)))
              ((not (plist-get (romacs-agent-options task) :parent))))
    (unless (and (equal (romacs-agent-tools--send-mode arguments) "auto")
                 (not (gethash "inReplyTo" arguments)))
      (user-error "First contact requires mode auto and no inReplyTo"))
    (when (string-blank-p (or (gethash "message" arguments) "")) (user-error "message is empty"))
    (romacs-agent-tools--check-message-target task)
    (remhash sender romacs-agent--contacts)
    t))

(defun romacs-agent-tools--message-to (sender target text mode &optional in-reply-to by-user)
  "Send TEXT from SENDER (a session, or nil) to TARGET as a message by MODE
\(`romacs-agent-tools--send-modes'), answering IN-REPLY-TO when given;
BY-USER, SENDER's user wrote it: an agent never interrupts a session
independent of its own.  A sibling's parent gets a copy with
its next wake.  Answer TARGET's task record (`romacs-agent-tools--ack')
and the message's id and number."
  (when (string-empty-p (string-trim (or text ""))) (user-error "message is empty"))
  (unless (member mode (cons "steer" romacs-agent-tools--send-modes))
    (user-error "mode must be one of %s" (string-join romacs-agent-tools--send-modes ", ")))
  (let* ((caller (and sender (romacs-agent-id sender)))
         (kind (romacs-agent-tools--kind sender target))
         (_ (when (and sender (not by-user) (equal kind "external") (equal mode "interrupt"))
              (user-error "Session %s is independent: its turn is not yours to interrupt, use mode auto or queue"
                          (romacs-agent-id target))))
         (_ (when (equal kind "parent")
              (romacs-agent-tools--check-message-target target)
              (romacs-agent--check-message-worktree target)))
         (numbered (romacs-agent-sent-numbered target (romacs-agent-tools--message kind sender in-reply-to by-user)))
         (message (if (equal mode "queue") (plist-put (copy-sequence numbered) :explicit-queue t) numbered))
         (replaced (and (equal mode "replace") (romacs-agent-tools--waiting-from target caller)))
         reason
         (delivery (romacs-agent-messages-observe
                    target message text
                    (lambda ()
                      (romacs-agent-tools--tell target text (intern mode) nil (list message) replaced nil
                                                (lambda (why) (setq reason why)))))))
    ;; Text no harness takes is never copied: it would ride every wake after.
    (when (and (equal kind "sibling") (romacs-agent--encodable-p (romacs-agent-item text)))
      (let ((parent (plist-get (romacs-agent-options target) :parent)))
        (puthash parent (append (gethash parent romacs-agent-tools--copies) (list (list sender target mode text)))
                 romacs-agent-tools--copies)))
    (let ((record (romacs-agent-sent-acked (romacs-agent-tools--ack target) message)))
      ;; What became of it, a steer asked for included: T3 Code's delivery.
      (puthash "delivery" (symbol-name delivery) record)
      (when reason (puthash "deliveryReason" reason record))
      record)))

(defun romacs-agent-tools--send (arguments)
  "Send ARGUMENTS' message to the caller's task, sibling or a contact.
Copy a sibling message to the common parent."
  (romacs-mcp-check-instance arguments)
  (let* ((caller (romacs-agent-tools--caller))
         (task (romacs-agent-tools--known (gethash "taskId" arguments)))
         (sender (and caller (romacs-agent-get caller)))
         (target (romacs-agent-summary-held task)))
    (pcase (romacs-agent-tools--send-route target caller (and sender (romacs-agent-summary-held sender)))
      ('reply (unless (or (romacs-agent-tools--contact-p sender task)
                          (romacs-agent-tools--take-contact sender task arguments))
                (user-error "You cannot send messages to session %s. %s"
                            (romacs-agent-id task)
                            (or (romacs-agent-tools--reply-route sender target) "Please ask the user."))))
      ('owner (romacs-agent-tools--own task caller "send it messages")))
    (romacs-agent-tools--message-to sender task (gethash "message" arguments)
                                    (romacs-agent-tools--send-mode arguments) (gethash "inReplyTo" arguments))))

(defun romacs-agent-tools--reply-ids (prefix received)
  "Return up to eight ids from RECEIVED, putting PREFIX matches first.
Order matches and the remaining ids by most recent first."
  (let ((groups (seq-group-by (lambda (id) (string-prefix-p prefix id))
                              (mapcar (lambda (message) (plist-get message :id)) received))))
    (seq-take (append (alist-get t groups) (alist-get nil groups)) 8)))

(defun romacs-agent-answer (session id text &optional mode by-user)
  "Answer the message ID SESSION received with TEXT, routed to its sender
whatever it is to SESSION, by MODE (`romacs-agent-tools--send-modes',
default queue), linked to ID.  BY-USER: SESSION's user wrote it (its
chat), said so to the sender, and SESSION's journal keeps that it was
answered.  Return the sender's task record with the answer's messageId;
a `user-error' for a message SESSION did not receive, one from outside
Romacs (its own channel's reply line says how), or a sender gone."
  (let* ((message (or (romacs-agent-received-message session id)
                      (if-let* ((received (romacs-agent-received session)))
                          (user-error "No received message %s. Use a full messageId: %s" id
                                      (string-join (romacs-agent-tools--reply-ids id received) ", "))
                        (user-error "No message %s. This session has no received message ids." id))))
         (sender-id (plist-get (plist-get message :from) :session))
         (sender (cond ((null sender-id)
                        ;; Its own channel's, when it came by one: the call to copy.
                        (user-error "Message %s came from outside Romacs. %s" id
                                    (romacs-agent--message-reply-line message session)))
                       ;; One a start left a row: loaded, to be answered.
                       ((romacs-agent-get sender-id))
                       (t (user-error "Message %s's sender, session %s, is gone" id sender-id))))
         ;; Its note first able to go: never an answer sent and its note lost.
         (record (progn (when by-user (romacs-agent--check-note session))
                        (romacs-agent-tools--message-to session sender text (or mode "queue") id by-user))))
    ;; An agent's answer is its tool call, in its journal; its user's is
    ;; this note.
    (when by-user
      (romacs-agent--note session (romacs-mcp--object "type" "replied" "message" id "reply" (gethash "messageId" record)
                                                      "byUser" t)))
    record))

(defun romacs-agent-tools--reply (arguments)
  "Answer the message messageId the caller received (`romacs-agent-answer')."
  (romacs-mcp-check-instance arguments)
  (romacs-agent-answer (or (when-let* ((id (romacs-agent-tools--caller))) (romacs-agent-get id))
                           (user-error "romacs_task_reply answers a message an agent session received: you are none"))
                       (or (gethash "messageId" arguments) (user-error "messageId is required"))
                       (gethash "text" arguments) (romacs-agent-tools--send-mode arguments)))

(provide 'romacs-agent-task)
;;; romacs-agent-task.el ends here
