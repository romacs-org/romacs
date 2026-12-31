;;; romacs-agent-record.el --- Decode the agent journal's data -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Purity: core

;;; Commentary:
;; The supervisor's journal format and Romacs's notes.  This library
;; translates records to values independently of the running session
;; and its transport.

;;; Code:

(defconst romacs-agent--legacy-sender-fields '((:claude-session . "claudeSession"))
  "Legacy external sender identity fields decoded even before drivers load.")

(defun romacs-agent--value (value)
  "VALUE, with JSON null and false as nil."
  (unless (memq value '(:null :false)) value))

(defun romacs-agent--time (value)
  "VALUE, read from a file, when it is a time, else nil: it can be anything."
  (and (numberp value) value))

(defun romacs-agent--image-caption (file)
  "The line telling a model where an attached image FILE is saved."
  (format "[Attached image saved at: %s]" file))

(defconst romacs-agent--image-caption-regexp
  "\\`\\[Attached image saved at: [^\n]*\\]\\'"
  "A text block that is an image's caption (`romacs-agent--image-caption'):
the image's, not the message's text.")

(defun romacs-agent--text-of (content)
  "The text of a message CONTENT: a string or a vector of blocks, images'
captions left out. Other shapes give the empty string."
  (if (not (vectorp content)) (if (stringp content) content "")
    (let ((attached (seq-some (lambda (block) (and (hash-table-p block) (not (gethash "text" block)))) content)))
      (mapconcat (lambda (block)
                   (let ((text (and (hash-table-p block) (gethash "text" block))))
                     (if (and (stringp text) (not (and attached (string-match-p romacs-agent--image-caption-regexp text))))
                         text ""))) content ""))))

(defun romacs-agent--message-sender-of (from sender-fields)
  "Decode a journal message's FROM object into a plist.
SENDER-FIELDS are the drivers' (`romacs-agent--driver-sender-fields'),
decoded besides the legacy `claudeSession'."
  (when (hash-table-p from)
    (let ((seen nil) (extra nil))
      (dolist (pair (append sender-fields romacs-agent--legacy-sender-fields))
        (unless (memq (car pair) seen)
          (push (car pair) seen)
          (push (car pair) extra)
          (push (romacs-agent--value (gethash (cdr pair) from)) extra)))
      (append (list :session (romacs-agent--value (gethash "session" from))
                    :name (romacs-agent--value (gethash "name" from))
                    :address (romacs-agent--value (gethash "address" from)))
              (nreverse extra)
              (list :by-user (eq (gethash "byUser" from) t))))))

(defun romacs-agent--message-of (object sender-fields)
  "The message (`romacs-agent-make-message') a journal record's OBJECT keeps.
SENDER-FIELDS as for `romacs-agent--message-sender-of'."
  (let ((from (gethash "from" object)) (wake (gethash "wake" object)))
    (append (list :id (gethash "id" object) :kind (gethash "kind" object)
                  :from (romacs-agent--message-sender-of from sender-fields)
                  :in-reply-to (romacs-agent--value (gethash "inReplyTo" object))
                  :text (romacs-agent--value (gethash "text" object))
                  :time (romacs-agent--time (gethash "t" object)))
            (and (integerp (gethash "number" object)) (list :number (gethash "number" object)))
            (and (numberp (gethash "sent" object)) (list :sent (gethash "sent" object)))
            (and (hash-table-p wake)
                 (list :wake (append (list :state (gethash "state" wake) :chars (gethash "chars" wake))
                                     (and (stringp (gethash "to" wake)) (list :to (gethash "to" wake)))))))))

(defun romacs-agent--messages-of (vector sender-fields)
  "The messages a journal record's VECTOR (its romacsMessages) keeps.
SENDER-FIELDS as for `romacs-agent--message-sender-of'."
  (and (vectorp vector)
       (mapcar (lambda (object) (romacs-agent--message-of object sender-fields)) (append vector nil))))

(defun romacs-agent--selection-of (object)
  "OBJECT, a journal's or manifest's selection, as a plist."
  (and (hash-table-p object)
       (list :model (romacs-agent--value (gethash "model" object))
             :effort (romacs-agent--value (gethash "effort" object))
             :provider (romacs-agent--value (gethash "provider" object)))))

(defun romacs-agent--attachments-of (items)
  "ITEMS, an attachments note's (romacs-agent-attachments.el), as an
event carries them: plists of :path :kind (image or file) :alt :size
:sha."
  (mapcar (lambda (item)
            (list :path (gethash "path" item)
                  :kind (pcase (gethash "kind" item) ("image" 'image) ("file" 'file) (other other))
                  :alt (romacs-agent--value (gethash "alt" item)) :size (romacs-agent--value (gethash "size" item))
                  :sha (romacs-agent--value (gethash "sha" item))))
          (append items nil)))

(defun romacs-agent--record-request (record)
  "The request id of RECORD, a user's message written, or nil."
  (let ((in (gethash "in" record)))
    (and (hash-table-p in) (gethash "romacsRequest" in))))

(defun romacs-agent--turn-request (record)
  "Return RECORD's numbered request if it can start a replay.
A Codex steer belongs to the turn that was already in progress."
  (when-let* ((request (romacs-agent--record-request record)))
    (unless (equal (gethash "method" (gethash "in" record)) "turn/steer") request)))

(defun romacs-agent--note-p (record type)
  "Whether RECORD is a journal note of TYPE."
  (let ((note (gethash "note" record)))
    (and (hash-table-p note) (equal (gethash "type" note) type))))

(defun romacs-agent--rollback-note-p (record)
  (romacs-agent--note-p record "rollback"))

(defun romacs-agent--record-cursor (record)
  "Driver state fields that RECORD changes about the conversation cursor."
  (cond ((romacs-agent--rollback-note-p record)
         (let ((at (gethash "at" (gethash "note" record) 'unknown)))
           (list :rolled-back t :resume-at (unless (eq at :null) at))))
        ;; Its conversation could not follow its directory: begun anew.
        ((and (romacs-agent--note-p record "cwd") (eq (gethash "lost" (gethash "note" record)) t))
         '(:rolled-back t :resume-at nil))
        ((romacs-agent--note-p record "renew")
         (let* ((note (gethash "note" record))
                (prompt (gethash "continue" note))
                (own (gethash "romacsOwn" note)))
           (list :rolled-back t :resume-at nil
                 :renew-kind (cond ((stringp (gethash "harness" note)) 'switch)
                                   ((equal (gethash "why" note) "clear") 'clear))
                 :renew-continuation (and (stringp prompt) prompt)
                 :renew-own (and (stringp own) own)
                 :renew-user (eq (gethash "userContinue" note) t)
                 :renew-messages (when-let* ((sender (gethash "continueFrom" note)) ((hash-table-p sender)))
                                   (list (plist-put (romacs-agent--message-of sender nil) :text prompt)))
                 :checkpoint-ready (romacs-agent--value (gethash "checkpoint" note)))))
        ((romacs-agent--record-request record)
         (if (eq (gethash "romacsBrief" (gethash "in" record)) t)
             '(:rolled-back nil :renew-kind nil :renew-continuation nil :renew-own nil :renew-user nil :renew-messages nil)
           '(:rolled-back nil :renew-kind nil)))))

(defun romacs-agent--record-prompt (input kept)
  "Input event for a per-turn INPUT, recovering KEPT text for its prompt."
  (let* ((prompt (gethash "prompt" input))
         (incoming (and kept (equal (plist-get kept :prompt) (secure-hash 'sha1 prompt)) kept)))
    (append (list :type 'input :text (if incoming (plist-get incoming :text) prompt)
                  :images (append (gethash "images" input) nil))
            (and incoming (list :messages (plist-get incoming :messages))))))

(defun romacs-agent--record-arrival (notice)
  "Decode a stored NOTICE, including the parent of an opening order."
  (when (hash-table-p notice)
    (let ((parent (gethash "delegator" notice)))
      (list (append (list :from (gethash "from" notice) :state (gethash "state" notice)
                          :text (gethash "text" notice))
                    (when (stringp parent) (list :delegator parent)))))))

(defun romacs-agent--record-input-context (input steer sender-fields)
  "The decoded context for INPUT's request, messages, or uuid, when present.
STEER is non-nil when the journal already records a turn under way.
SENDER-FIELDS as for `romacs-agent--message-sender-of'."
  (let ((request (gethash "romacsRequest" input))
        (messages (romacs-agent--messages-of (gethash "romacsMessages" input) sender-fields))
        (notice (gethash "romacsNotice" input))
        (own (romacs-agent--value (gethash "romacsOwn" input)))
        (queued (gethash "romacsQueued" input)) (uuid (gethash "uuid" input)))
    (when (or request messages notice own (stringp queued) (stringp uuid))
      (append (and request (list :request request))
              (when-let* ((brief (gethash "romacsHandoff" input)) ((stringp brief))) (list :handoff brief))
              (and (stringp queued) (list :queued queued))
              (and (stringp uuid) (list :uuid uuid))
              (and notice (list :arrivals (romacs-agent--record-arrival notice)))
              (and messages (list :messages messages))
              (and own (list :own own))
              (and steer (list :steer t))))))

(defun romacs-agent--record-notice (event)
  "Keep the complete prompt behind EVENT's shorter notice."
  (if-let* ((notice (car (plist-get event :arrivals))))
      (plist-put (copy-sequence event) :arrivals (list (cl-list* :full (plist-get event :text) notice)))
    event))

(defun romacs-agent--unconfirmed-steers (events)
  "Keep EVENTS visible when a turn ends without confirming their intake."
  (mapcar (lambda (event) (append '(:unconfirmed t) event)) events))

(defun romacs-agent--status-state (name)
  "Map host status string NAME to a `romacs-agent' state symbol, or nil."
  (pcase name
    ("starting" 'starting) ("running" 'running) ("ask" 'waiting-approval)
    ("idle" 'idle) ("unstarted" 'unstarted) ("exited" 'ended)))

(defun romacs-agent--status-handover (status done prior)
  "Restore the handover decision from STATUS through DONE.
A dead host lost any turn it left open. On attach the turn is still
running, and a false cut flag cannot erase a refusal seen in replay.
An older host omits the flag: keep PRIOR for the same end."
  (let* ((turn (gethash "turnSeq" status))
         (open (and (integerp turn) (> turn done)))
         ;; The file reader decodes JSON false as nil.
         (cut (gethash "lastTurnCut" status :absent)))
    (cond ((and open (not (gethash "attached" status))) 'cut)
          ((eq cut t) 'cut)
          ((and (not open) (eq cut :absent)) prior)
          ((eq prior 'refused) prior))))

(defun romacs-agent--record-exit (state status)
  "Release the steers held in STATE before the harness exits with STATUS."
  (nconc (romacs-agent--unconfirmed-steers (plist-get state :deferred-steers)) (list (list :type 'exit :status status))))

(defun romacs-agent--annotate-input-events (events context)
  "Add journal CONTEXT to each input event in EVENTS."
  (if context
      (mapcar (lambda (event)
                (if (eq (plist-get event :type) 'input) (append event context) event))
              events)
    events))

(defun romacs-agent--record-answer (note)
  "Attribution event for the approval answer in NOTE."
  (let ((by (or (romacs-agent--value (gethash "by" note)) "unknown"))
        (answers (gethash "answers" note)))
    ;; Protocol 1.0 clients may read only :by.
    (list :type 'attributed :request-id (gethash "request" note) :by by
          :actor (list :kind by :login (romacs-agent--value (gethash "login" note))
                       :client (romacs-agent--value (gethash "client" note)))
          :decision (gethash "decision" note) :scope (gethash "scope" note)
          :reason (romacs-agent--value (gethash "reason" note))
          :answers (and (hash-table-p answers) (> (hash-table-count answers) 0) answers))))

(defun romacs-agent--record-resume-event (note)
  "Decode the automatic resume status in NOTE."
  (pcase (gethash "state" note)
    ("scheduled" (list :type 'record-status :kind 'resume-scheduled :at (gethash "at" note)))
    ("fired" (list :type 'record-status :kind 'resume-fired :on (gethash "on" note)))
    (_ (list :type 'record-status :kind 'resume-cancelled :why (gethash "why" note)))))

(defun romacs-agent--attachment-record-kind (record notes-only)
  "Classify RECORD received by an attachment.
NOTES-ONLY is non-nil when the connection was opened for a notes host."
  (cond ((not (hash-table-p record)) nil)
        ((equal (gethash "storage" record) "failing") 'storage-failing)
        ((equal (gethash "storage" record) "gap") 'storage-gap)
        ((gethash "refused" record) (if notes-only 'notes-refused 'refused))
        ((gethash "attached" record)
         (cond (notes-only 'notes-attached)
               ((eq (gethash "notesOnly" record) t) 'unexpected-notes-host)
               (t 'attached)))
        (t 'journal)))

(defun romacs-agent--frame-history (heading history)
  "Put HEADING before HISTORY and separate it from the next prompt."
  (concat heading "\n\n" history "\n\n---\n\n"))

(defun romacs-agent--record-renewal (note)
  "Decode a renewal NOTE.  A legacy brief is its own complete history."
  (let* ((harness (gethash "harness" note))
         (frame (gethash "brief" note))
         (brief (and (stringp frame) (not (string-empty-p frame)) frame))
         (history (gethash "handoff" note)))
    (append (list :type 'renewed :why (romacs-agent--value (gethash "why" note))
                  :from (romacs-agent--value (gethash "from" note))
                  :to (romacs-agent--value (gethash "to" note))
                  :brief brief :handoff (if (and brief (stringp history) (not (string-empty-p history)))
                                            history brief)
                  :provider (romacs-agent--value (gethash "provider" note))
                  :switch (stringp harness))
            (and (stringp harness) (list :harness harness :selection (romacs-agent--selection-of note))))))

(defun romacs-agent--record-note-event (note &optional sender-fields)
  "Translate NOTE into its event when it names one.
SENDER-FIELDS, for a note of messages, as for `romacs-agent--message-sender-of'."
  (pcase (gethash "type" note)
    ;; The instance it was launched on and the credentials stamp its launch
    ;; found there (`romacs-agent--launch'), when said.
    ;; The harness it runs, when said, by name: its records are that harness's.
    ("run" (append (if (eq (gethash "stamp" note 'absent) 'absent) (list :type 'run)
                     (list :type 'run :stamp (romacs-agent--value (gethash "stamp" note))
                           :credentials (romacs-agent--value (gethash "credentials" note))
                           :provider (romacs-agent--value (gethash "provider" note))))
                   (and (stringp (gethash "harness" note)) (list :harness (gethash "harness" note)))
                   (and (stringp (gethash "hostRun" note)) (list :host-run (gethash "hostRun" note)))
                   (and (eq (gethash "resumeTurn" note) t) (list :resume-turn t))
                   (and (eq (gethash "forMessage" note) t) (list :for-message t))))
    ("answer" (romacs-agent--record-answer note))
    ("selection" (list :type 'selection
                       :from (romacs-agent--selection-of (gethash "from" note))
                       :to (romacs-agent--selection-of (gethash "to" note))))
    ("replied" (list :type 'replied :message (gethash "message" note)
                     :reply (gethash "reply" note) :by-user (eq (gethash "byUser" note) t)))
    ("messages" (list :type 'incoming :text (gethash "text" note) :prompt (gethash "prompt" note)
                      :messages (romacs-agent--messages-of (gethash "messages" note) sender-fields)))
    ("checkpoint" (list :type 'checkpoint :source (gethash "source" note)
                        :run (gethash "run" note) :turn (gethash "turn" note)
                        :marker (gethash "marker" note) :continue (romacs-agent--value (gethash "continue" note))))
    ("renew" (romacs-agent--record-renewal note))
    ("attachments" (list :type 'attachments :id (gethash "id" note)
                         :attachments (romacs-agent--attachments-of (gethash "items" note))
                         :compare (append (romacs-agent--value (gethash "compare" note)) nil)))
    ("handoff" (list :type 'record-status :kind 'handoff :from (gethash "from" note)
                     :to (gethash "to" note) :why (gethash "why" note) :resets (gethash "resets" note)))
    ("resume" (romacs-agent--record-resume-event note))
    ("cwd" (list :type 'cwd :from (gethash "from" note) :to (gethash "to" note) :lost (eq (gethash "lost" note) t)
                 :anew (romacs-agent--value (gethash "anew" note))))
    ("fork" (list :type 'forked :from (gethash "from" note) :title (gethash "title" note)
                  :seq-from (gethash "seq" note) :turns (gethash "turns" note) :after (gethash "after" note)))
    ("rollback" (list :type 'rolled-back :to (gethash "to" note) :turns (gethash "turns" note)
                      :prompt (gethash "prompt" note) :files (eq (gethash "files" note) t)
                      :note-id (gethash "romacsNote" note)))))

(defun romacs-agent--record-note-events (note &optional sender-fields)
  "Translate the journal NOTE to events in order.
SENDER-FIELDS as for `romacs-agent--record-note-event'."
  (pcase (gethash "type" note)
    ("stopped" (list (list :type 'stopped :turn (gethash "turn" note))))
    ("plan"
     (let ((on (eq (gethash "on" note) t)))
       (list (list :type 'plan-switch :on on)
             (list :type 'status :text (if on "plan mode" "plan mode off")))))
    ("mode"
     (let ((mode (gethash "mode" note))
           (label (gethash "label" note)))
       (list (list :type 'plan-switch :on (equal mode "plan"))
             (list :type 'mode :permission-mode mode)
             (list :type 'status :text (format "mode: %s" (or label mode))))))
    (_
     (when-let* ((event (romacs-agent--record-note-event note sender-fields)))
       (list event)))))

(provide 'romacs-agent-record)
;;; romacs-agent-record.el ends here
