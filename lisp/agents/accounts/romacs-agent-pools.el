;;; romacs-agent-pools.el --- Account polling, refresh and moves -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Poll accounts through a session or its harness.  A move that restarts
;; a session uses the resume handler installed by `romacs-agent-launch'.
;; `romacs-agent-room' owns account availability and pool selection.

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-drivers)
(require 'romacs-agent-providers)
(require 'romacs-agent-usage)
(require 'romacs-agent-room)
(require 'romacs-agent-attach)
(require 'romacs-agent-selection)
(require 'romacs-agent-launch)
(require 'romacs-quantity)

;;; Asking spent accounts again

(defcustom romacs-agent-room-check-interval nil
  "Seconds between automatic usage checks, or nil to disable polling.
Set to 600 to check accounts at their limit every ten minutes for an
early reset.  This also lets Agy refresh stale usage after a turn.
With nil, turn reports, scheduled resumes and manual checks with
`romacs-agent-refresh' still work."
  :type '(choice (number :tag "Seconds") (const :tag "Never" nil))
  :group 'romacs-agent)

(defvar romacs-agent--room-timer nil
  "The timer asking the spent accounts again (`romacs-agent-check-room').")

(defvar romacs-agent--room-asking (make-hash-table :test #'equal)
  "The instances whose usage is being asked now, each to t.")

(defvar romacs-agent-tools--resumes (make-hash-table :test #'eq :weakness 'key)
  "Each session waiting to resume to (TIME . TIMER).")

(defun romacs-agent--waiting-for-scope-p (session provider)
  "Whether SESSION awaits evidence about PROVIDER's model quota."
  (and (member provider (plist-get (romacs-agent-limited session) :spent))
       (if (eq (romacs-agent-harness session) 'agy)
           (romacs-agent--agy-shared-quota-p (romacs-agent--limit-model session))
         (romacs-agent--limit-model session))))

(defun romacs-agent--still-refused-p (session provider)
  "Whether PROVIDER refused SESSION below full and has yet to recover.
An unchanged poll still reports room.  Wait for that window's reset
or a lower reading in the same window."
  (let ((limit (romacs-agent-limited session)))
    (when (equal provider (plist-get limit :provider))
      (pcase (plist-get limit :below-full)
        (`[,window ,used ,reset]
         (and (< (float-time) reset)
              (let* ((windows (plist-get (romacs-agent--room-get provider) :windows))
                     (now (plist-get (cdr (assoc window windows)) :used)))
                (or (not now) (>= now used)))))))))

(defun romacs-agent--quota-returned-p (session provider)
  "Whether PROVIDER reports room for SESSION, including its scope."
  (let ((model (romacs-agent--limit-model session)))
    (and (not (romacs-agent--still-refused-p session provider))
         (not (memq (plist-get (romacs-agent--limit-room provider model) :status) '(rejected unavailable)))
         (or (not (romacs-agent--waiting-for-scope-p session provider))
             (romacs-agent--model-room-p provider model)))))

(defun romacs-agent--room-spent-instances ()
  "The enabled instances at their limit whose usage can be asked."
  (cl-remove-if-not (lambda (i) (and (plist-get i :enabled)
                                     (or (not (romacs-agent-room (plist-get i :name)))
                                         (cl-loop for s being the hash-keys of romacs-agent-tools--resumes
                                                  thereis (romacs-agent--waiting-for-scope-p s (plist-get i :name))))
                                     (let ((driver (romacs-agent--driver-of (plist-get i :harness))))
                                       (or (plist-get driver :usage) (plist-get driver :usage-request)))))
                    (romacs-agent-instances)))

(defun romacs-agent--room-watch (&optional first)
  "Ask the spent accounts again every `romacs-agent-room-check-interval'
while there is one (the first time in FIRST seconds, default that
interval); with none, stop."
  (let ((due (and romacs-agent-room-check-interval (romacs-agent--room-spent-instances))))
    (cond ((and due (not romacs-agent--room-timer))
           (setq romacs-agent--room-timer
                 (run-at-time (or first romacs-agent-room-check-interval) romacs-agent-room-check-interval
                              #'romacs-agent-check-room)))
          ((and (not due) romacs-agent--room-timer)
           (cancel-timer romacs-agent--room-timer)
           (setq romacs-agent--room-timer nil)))))

(defun romacs-agent-check-room ()
  "Ask each account at its limit for its usage now, without a turn
\(`romacs-agent--ask-usage'), so one with room again draws new work, and
what waited for its reset goes on."
  (interactive)
  (dolist (instance (romacs-agent--room-spent-instances))
    (let ((name (plist-get instance :name)))
      (unless (gethash name romacs-agent--room-asking)
        (puthash name t romacs-agent--room-asking)
        (romacs-agent--ask-usage instance (lambda (_outcome) (remhash name romacs-agent--room-asking))))))
  (romacs-agent--room-watch))

(defun romacs-agent--refresh-stale-usage (session event)
  "Poll SESSION's account usage after a live turn when its harness exposes
`:usage' but does not push `rate-limit' updates during turns."
  (when (and romacs-agent-room-check-interval
             (eq (plist-get event :type) 'done)
             (romacs-agent-caught-up session)
             (not (romacs-agent--replay-copy-p session)))
    (let* ((provider (romacs-agent-provider session))
           (instance (and provider (romacs-agent--instance provider (romacs-agent-harness session))))
           (driver (and instance (romacs-agent--driver-of (plist-get instance :harness))))
           (checked (or (plist-get (romacs-agent--room-get provider) :time) 0)))
      (when (and instance
                 (plist-get driver :usage)
                 (not (plist-get driver :usage-request))
                 (not (gethash provider romacs-agent--room-asking))
                 (>= (- (float-time) checked) romacs-agent-room-check-interval))
        (puthash provider t romacs-agent--room-asking)
        (romacs-agent--ask-usage instance (lambda (_outcome) (remhash provider romacs-agent--room-asking)))))))

(add-hook 'romacs-agent-event-functions #'romacs-agent--refresh-stale-usage)

;;; Asking an account's usage

(defun romacs-agent--note-paused (provider why &optional asked)
  "Mark instance PROVIDER's limits as not askable now, WHY: they stay as
last checked.  ASKED, when the failed ask began (now by default): limits
checked since then are not marked."
  (romacs-agent-note-room provider (list :type 'rate-limit :paused why :time (or asked (float-time)))))

(defun romacs-agent--usage-session (name)
  "A session of instance NAME its harness can be asked its account's
usage by: attached already (a timer attaches none), its replay over, an
idle one first; nil with none."
  (let ((ready (cl-remove-if-not
                (lambda (s) (and (equal (romacs-agent-provider s) name) (romacs-agent--live-p s)
                                 (process-live-p (romacs-agent-connection s))
                                 (romacs-agent--harness-get s :usage-request)))
                (romacs-agent-sessions))))
    (or (cl-find 'idle ready :key #'romacs-agent-state) (car ready))))

(defun romacs-agent--ask-session-usage (name)
  "Ask a session of instance NAME (`romacs-agent--usage-session') for its
account's usage, by its driver's :usage-request: its answer comes as its
`rate-limit' report.  The session asked, or nil when none could be."
  (when-let* ((session (romacs-agent--usage-session name))
              (line (funcall (romacs-agent--harness-get session :usage-request) session)))
    (romacs-agent--line session line)
    session))

(defconst romacs-agent--usage-answer-seconds 30
  "Seconds a session asked for its account's usage has to answer before
the account is asked by its harness itself instead.")

(defun romacs-agent--probe-usage (instance probe callback)
  "Run INSTANCE's usage PROBE (its driver's :usage-probe); CALLBACK as a
driver's :usage calls it, its report as of when it was asked: a turn's
report made meanwhile is newer."
  (let ((asked (float-time)))
    (pcase (funcall probe instance)
      ((and (pred consp) words)
       (romacs-agent--probe-process
        instance words
        (lambda (outcome)
          (pcase outcome
            (`(:report ,report) (funcall callback (append report (list :time asked))))
            (_ (funcall callback nil (cadr outcome)))))))
      (why (funcall callback nil (or why "only its sessions can say"))))))

(defun romacs-agent--usage-asker (instance)
  "How INSTANCE's harness is asked its account's usage with no session, a
function of a callback (its driver's :usage or :usage-probe), or nil."
  (let* ((harness (plist-get instance :harness)) (driver (romacs-agent--driver-of harness)))
    (if-let* ((usage (plist-get driver :usage)))
        (apply-partially usage (romacs-agent--home harness (plist-get instance :config-dir)))
      (when-let* ((probe (plist-get driver :usage-probe)))
        (apply-partially #'romacs-agent--probe-usage instance probe)))))

(defun romacs-agent--ask-harness-usage (instance answer)
  "Ask INSTANCE's usage of its harness (`romacs-agent--usage-asker'), kept
as its report (`romacs-agent-note-room'), or its limits marked paused with why
\(`romacs-agent--note-paused'); ANSWER as `romacs-agent--ask-usage'."
  (let* ((name (plist-get instance :name))
         (usage (romacs-agent--usage-asker instance))
         (asked (float-time))
         (failed (lambda (why)
                   (with-demoted-errors "romacs-agent: marking usage paused: %S" (romacs-agent--note-paused name why asked))
                   (funcall answer (list :error why)))))
    (if (not usage)
        (funcall answer nil)
      (condition-case err
          (funcall usage
                   (lambda (report &optional why)
                     (if (not report)
                         (funcall failed (or why "not known"))
                       (with-demoted-errors "romacs-agent: keeping usage: %S" (romacs-agent-note-room name report))
                       (funcall answer (list :report report)))))
        (error (funcall failed (error-message-string err)))))))

(defun romacs-agent--ask-usage (instance answer)
  "Ask INSTANCE's usage, without a turn: of a session of it when one can
say, else of its harness (`romacs-agent--ask-harness-usage').  ANSWER
with (:asked SESSION-ID), its report to come, the harness asked after all
when none came in `romacs-agent--usage-answer-seconds' (its session ended,
say);
\(:report EVENT), kept; (:error WHY), its limits then marked paused; or
nil when its harness cannot say."
  (let ((name (plist-get instance :name)) (asked (float-time)))
    (if-let* ((session (condition-case nil (romacs-agent--ask-session-usage name) (error nil))))
        (progn
          (run-at-time romacs-agent--usage-answer-seconds nil
                       (lambda ()
                         (unless (> (or (plist-get (romacs-agent--room-get name) :time) 0) asked)
                           (romacs-agent--ask-harness-usage instance #'ignore))))
          (funcall answer (list :asked (romacs-agent-id session))))
      (romacs-agent--ask-harness-usage instance answer))))

(unless romacs-agent--room-watch-function
  (setq romacs-agent--room-watch-function #'romacs-agent--room-watch)
  (when romacs-agent--room-loaded
    (romacs-agent--room-watch romacs-agent--room-initial-delay)))

;;; Asking every account again

(defun romacs-agent--refresh-line (result)
  "RESULT, one account's of `romacs-agent-refresh', as a line."
  (let ((name (car result)) (usage (plist-get (cdr result) :usage)) (models (plist-get (cdr result) :models)))
    (format "%s: %s; %s" (propertize name 'face 'bold)
            (pcase usage
              (`(:report ,report)
               (let ((summary (romacs-agent-usage-summary (romacs-agent-usage-apply nil report 0) (float-time))))
                 (if (plist-get summary :window)
                     (format "usage %d%% (%s)" (round (* 100 (plist-get summary :used))) (plist-get summary :window))
                   "usage checked")))
              (`(:asked ,session) (format "usage asked of session %s" session))
              (`(:error ,why) (format "usage not known: %s" why))
              (_ "no usage to ask"))
            (pcase models
              (`(:models ,rows) (romacs-counted (length rows) "model"))
              (`(:error ,why) (format "models not asked: %s" why))
              (_ "models not asked")))))

(defun romacs-agent--refresh-say (results)
  (message "%s" (if results (mapconcat #'romacs-agent--refresh-line results "\n") "No agent account is enabled")))

;;;###autoload
(defun romacs-agent-refresh (&optional done)
  "Ask every enabled account, now, for its usage (`romacs-agent--ask-usage')
and its models (`romacs-agent-refresh-models'), kept for the pickers.
For a change Romacs has not seen yet: a usage limit reset or lifted, or
a newly released model.

An account's harness that must not be asked now, its sign-in due to
renew, say, says why.  DONE, when given, is called once every answer is
in, with a list of (NAME :usage OUTCOME :models OUTCOME), an outcome
being (:report EVENT), (:asked SESSION-ID), (:models ROWS), (:error
TEXT), or nil when the harness cannot be asked; interactively, each
account's is said."
  (interactive (list #'romacs-agent--refresh-say))
  (let* ((instances (romacs-agent--enabled-instances))
         (results (mapcar (lambda (i) (list (plist-get i :name) :usage nil :models nil)) instances))
         ;; One for the asking itself: an answer that comes at once ends nothing.
         (pending 1)
         (settle (lambda () (when (and (zerop (cl-decf pending)) done) (funcall done results))))
         (answer (lambda (name key)
                   (cl-incf pending)
                   (let ((once nil))
                     (lambda (outcome)
                       (unless once
                         (setq once t)
                         (setf (plist-get (cdr (assoc name results)) key) outcome)
                         (funcall settle)))))))
    (when (called-interactively-p 'interactive)
      (message "Asking %d agent accounts..." (length instances)))
    (dolist (instance instances)
      (let ((name (plist-get instance :name)))
        (romacs-agent--ask-usage instance (funcall answer name :usage))
        (romacs-agent--refresh-models-one instance (funcall answer name :models))))
    (funcall settle)
    results))

;;; Moving to another account

(defun romacs-agent--limit-file (session)
  "SESSION's refusal chain survives a move, which rewrites the manifest."
  (when-let* ((dir (romacs-agent-dir session)))
    (expand-file-name "limit.json" dir)))

(defun romacs-agent--refused-accounts (session)
  "Map each account refusing this continuation to its reset, or t if unknown.
A fresh prompt never inherits an earlier turn's refusals."
  (let ((saved (when-let* (((romacs-agent-limited session))
                           ((equal (romacs-agent-own-turn session) romacs-agent--limit-continue))
                           (file (romacs-agent--limit-file session)))
                 (romacs-agent--read-json file))))
    (if (hash-table-p saved) saved (make-hash-table :test #'equal))))

(defun romacs-agent--limit-model (session)
  "Model whose quota stopped SESSION, if known."
  (or (plist-get (romacs-agent-limited session) :model)
      (and (eq (romacs-agent-harness session) 'agy)
           (or (romacs-agent-model session) (plist-get (romacs-agent-options session) :model)))))

(defun romacs-agent--next-account (session &optional reset)
  "Take the first account for SESSION that can take this turn.
While waiting, only consider accounts spent when the wait began.
Outside a RESET skip the current account and unexpired refusals."
  (let ((tried (unless reset (romacs-agent--refused-accounts session)))
        (now (float-time))
        (spent (plist-get (romacs-agent-limited session) :spent)))
    (cl-loop for instance in (romacs-agent-pool (romacs-agent-harness session))
             for name = (plist-get instance :name)
             for refused = (and tried (gethash name tried))
             when (and (or reset (not (equal name (romacs-agent-provider session))))
                       (or (not refused) (and (numberp refused) (<= refused now)))
                       (or (not spent) (and (member name spent) (not (romacs-agent--still-refused-p session name))))
                       (not (memq (plist-get (romacs-agent--limit-room name (romacs-agent--limit-model session)) :status)
                                  '(unavailable rejected))))
             return name)))

(defun romacs-agent--wait-accounts (session)
  "Accounts that can reset SESSION's refusal and their usage summaries.
An account-wide refusal can precede its full usage report.  In that
case use the last known reset on that account alone."
  (let ((account (unless (plist-get (romacs-agent-limited session) :model)
                   (plist-get (romacs-agent-limited session) :provider))))
    (cl-loop for i in (romacs-agent-pool (romacs-agent-harness session))
             for name = (plist-get i :name)
             for room = (romacs-agent--limit-room name (romacs-agent--limit-model session))
             for reset = (plist-get room :resets)
             when (or (eq (plist-get room :status) 'rejected)
                      (and (equal name account) reset (> reset (float-time))))
             collect (cons name room))))

(defun romacs-agent--waiting-limit (limit accounts)
  "Keep the ACCOUNTS awaited by LIMIT and any below-full refusal."
  (let ((room (cdr (assoc (plist-get limit :provider) accounts))))
    (append (list :spent (mapcar #'car accounts))
            (when (eq (plist-get room :status) 'allowed)
              (list :below-full (vector (plist-get room :window) (plist-get room :used) (plist-get room :resets))))
            (romacs-agent--without limit '(:spent :below-full)))))

(defun romacs-agent--earliest-reset (accounts)
  "First known reset in ACCOUNTS from `romacs-agent--wait-accounts'."
  (let ((times (cl-loop for (_ . room) in accounts for reset = (plist-get room :resets) when reset collect reset)))
    (when times (apply #'min times))))

(defun romacs-agent-move-on (session &optional why)
  "Move SESSION, its conversation as is, to the next account of its pool
with room for this turn (`romacs-agent--next-account'), journaling
the move and WHY (default: asked).  Once it takes effect, a session whose
last turn stopped at its limit is told to go on there.  Return the
account; with none, a `user-error' saying when the first resets."
  (let* ((harness (romacs-agent-harness session))
         (target (or (romacs-agent--next-account session)
                     (let ((resets (romacs-agent--earliest-reset (romacs-agent--wait-accounts session))))
                       (user-error "Every %s account is at its limit%s" harness
                                   (if resets (format-time-string ": the first resets at %a %H:%M" resets) "")))))
         (from (romacs-agent-provider session))
         (room (romacs-agent-room-of from))
         (wanted (romacs-agent--wanted session)))
    ;; The same move asked again while it is pending: nothing new.
    (unless (equal (plist-get wanted :provider) target)
      (when-let* ((limit (romacs-agent-limited session))
                  ((not (plist-get limit :spent)))
                  (file (romacs-agent--limit-file session)))
        (let ((tried (romacs-agent--refused-accounts session))
              (quota (romacs-agent--limit-room from (romacs-agent--limit-model session))))
          (puthash from (or (and (eq (plist-get quota :status) 'rejected) (plist-get quota :resets)) t) tried)
          (romacs-agent--write-json file tried)))
      (romacs-agent--note session (romacs-mcp--object "type" "handoff" "from" from "to" target "why" (or why "asked")
                                                      "window" (or (plist-get room :window) :null)
                                                      "resets" (or (plist-get room :resets) :null)))
      (romacs-agent-select session (plist-get wanted :model) (plist-get wanted :effort) target))
    target))

;;; Sessions waiting for an account's limit to reset

(defun romacs-agent--resume-limit (session)
  "Record the refusal behind SESSION's reset for a status-only restore."
  (let ((limit (romacs-agent-limited session)))
    (romacs-mcp--object "provider" (romacs-agent-provider session)
                        "doneSeq" (romacs-agent-done-seq session)
                        "model" (or (romacs-agent--limit-model session) :null)
                        "resets" (or (plist-get limit :resets) :null)
                        "belowFull" (or (plist-get limit :below-full) :null)
                        "spent" (vconcat (plist-get limit :spent)))))

(defun romacs-agent--restore-limit (session saved)
  "Recover SAVED only for SESSION's same sleeping turn and account.
A cold host status reports completion but omits the refusal."
  (when-let* (((hash-table-p saved))
              (provider (gethash "provider" saved))
              ((equal provider (romacs-agent-provider session)))
              (seq (gethash "doneSeq" saved))
              ((and (integerp seq) (> seq 0) (= seq (romacs-agent-done-seq session))))
              ((romacs-agent-reaped-p session))
              (status (romacs-agent--read-status session))
              ((eql seq (gethash "doneSeq" status)))
              ((<= (or (gethash "turnSeq" status) 0) seq))
              ((not (romacs-agent-limited session))))
    (setf (romacs-agent-limited session)
          (list :provider provider :model (gethash "model" saved) :resets (gethash "resets" saved)
                :below-full (gethash "belowFull" saved) :spent (append (gethash "spent" saved) nil)))))

(defun romacs-agent-resume-time (session)
  "When SESSION resumes by itself at its limit's reset, or nil; for a
session made from its row (`romacs-agent-index-session'), as the row
says."
  (or (car (gethash session romacs-agent-tools--resumes))
      (plist-get (romacs-agent-options session) :resume-at)))

(defun romacs-agent-tools--put-resume (session pending)
  "Make PENDING, (TIME . TIMER) or nil for none, SESSION's resume at its
limit's reset (`romacs-agent-tools--resumes'): its summary's
`romacs-agent-resume-time' follows."
  (if pending (puthash session pending romacs-agent-tools--resumes) (remhash session romacs-agent-tools--resumes))
  (when (and pending (romacs-agent--limit-model session)) (romacs-agent--room-watch))
  (romacs-agent--summary-stale (romacs-agent-id session)))

(provide 'romacs-agent-pools)
;;; romacs-agent-pools.el ends here
