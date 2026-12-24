;;; romacs-agent-instance-tests.el --- A session going on under another instance -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-test-notes)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-tools)
  (require 'romacs-agent-claude)
  (require 'romacs-agent-codex)
  (require 'romacs-agent-test-attached))

(defconst romacs-agent-instance-tests--id "5e55105e-0000-4000-8000-000000000000")

(defmacro romacs-agent-instance-tests--with (&rest body)
  "BODY with instances claude (directory `one'), claude2 (`two') and
codex, and `session', an ended Claude Code session under claude whose
conversation is in `one'; `told' collects what a task is told."
  (declare (indent 0))
  `(let* ((root (make-temp-file "romacs-switch-" t))
          ;; Its reports kept here, never in the real state root.
          (process-environment (cons (concat "XDG_STATE_HOME=" root "/state") process-environment))
          (one (expand-file-name "one" root)) (two (expand-file-name "two" root))
          (codex-home (expand-file-name "codex" root))
          (romacs-agent-providers (list (cons "claude" one) (cons "claude2" two) (cons "codex" codex-home)))
          (romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (romacs-agent--room (make-hash-table :test #'equal))
          (romacs-agent--room-loaded t)
          (romacs-agent-tools--answered (make-hash-table :test #'equal))
          (romacs-agent-tools--pending (make-hash-table :test #'equal))
          (session (romacs-agent--make :id romacs-agent-instance-tests--id :harness 'claude :provider "claude"
                                       :config-dir one :cwd root :title "lane" :state 'ended :turns 2 :caught-up t
                                       :dir (expand-file-name "session" root)
                                       :options '(:model "opus" :parent "lead" :wake "end")))
          (told nil))
     (dolist (dir (list one two codex-home (romacs-agent-dir session))) (make-directory dir t))
     (cl-flet ((put (file text) (let ((path (expand-file-name file one)))
                                  (make-directory (file-name-directory path) t)
                                  (write-region text nil path))))
       (put (format "projects/-proj/%s.jsonl" romacs-agent-instance-tests--id) "{\"turn\":1}\n{\"turn\":2}\n")
       (put (format "projects/-proj/%s/tool-results/r1.txt" romacs-agent-instance-tests--id) "result")
       (put (format "file-history/%s/f1" romacs-agent-instance-tests--id) "before")
       (put (format "session-env/%s/env" romacs-agent-instance-tests--id) "X=1"))
     (puthash (romacs-agent-id session) session romacs-agent--sessions)
     (romacs-agent--manifest session nil)
     (cl-letf (((symbol-function 'romacs-agent-tools--tell) (lambda (task text &rest _) (push (cons task text) told) 'queued))
               ((symbol-function 'run-at-time) #'ignore))
       (unwind-protect (progn ,@body) (delete-directory root t)))))

(ert-deftest romacs-agent-instance-moves-the-conversation ()
  (romacs-agent-instance-tests--with
    ;; Not running: in effect at once.
    (should (romacs-agent-select session "opus" nil "claude2"))
    (should (equal (romacs-agent-provider session) "claude2"))
    (should (equal (romacs-agent-config-dir session) two))
    (dolist (file (list (format "projects/-proj/%s.jsonl" romacs-agent-instance-tests--id)
                        (format "projects/-proj/%s/tool-results/r1.txt" romacs-agent-instance-tests--id)
                        (format "file-history/%s/f1" romacs-agent-instance-tests--id)
                        (format "session-env/%s/env" romacs-agent-instance-tests--id)))
      (should (file-exists-p (expand-file-name file two))))
    ;; The same session: its id, tasks and options; its record says where it runs.
    (should (equal (plist-get (romacs-agent-options session) :parent) "lead"))
    (let ((manifest (romacs-agent--read-json (expand-file-name "manifest.json" (romacs-agent-dir session)))))
      (should (equal (gethash "provider" manifest) "claude2"))
      (should (equal (gethash "configDir" manifest) two)))
    ;; And back: what it said there comes with it.
    (write-region "{\"turn\":3}\n" nil (expand-file-name (format "projects/-proj/%s.jsonl" romacs-agent-instance-tests--id) two) t)
    (romacs-agent-select session "opus" nil "claude")
    (should (equal (romacs-agent-provider session) "claude"))
    (should (string-match-p "turn\":3" (with-temp-buffer
                                        (insert-file-contents (expand-file-name (format "projects/-proj/%s.jsonl" romacs-agent-instance-tests--id) one))
                                        (buffer-string))))))

(ert-deftest romacs-agent-instance-a-restart-under-way-takes-the-last-choice ()
  (romacs-agent-instance-tests--with
    (setf (romacs-agent-pending-selection session) (list :state 'restarting :model "opus" :provider "claude2"))
    (romacs-agent-select session "opus" nil "claude")
    (should (equal (plist-get (romacs-agent-pending-selection session) :provider) "claude"))))

(ert-deftest romacs-agent-instance-a-fork-moves-once-it-has-spoken ()
  (romacs-agent-instance-tests--with
    (setf (romacs-agent-options session) (append '(:fork "5ource00-0000-4000-8000-000000000000") (romacs-agent-options session)))
    (should-error (romacs-agent-select session "opus" nil "claude2") :type 'user-error)
    (setf (romacs-agent-input-seq session) 3)
    (should (romacs-agent-select session "opus" nil "claude2"))))

(ert-deftest romacs-agent-instance-a-moved-import-is-not-its-old-conversation ()
  (romacs-agent-instance-tests--with
    (let* ((thread "7h7ead00-0000-4000-8000-000000000000")
           (process-environment (cons (concat "XDG_STATE_HOME=" root "/state") process-environment))
           (id (romacs-agent--import-id 'claude one thread))
           (dir (expand-file-name id (romacs-agent--state-root))))
      (make-directory dir t)
      ;; Recorded under its identity on claude, since moved to claude2.
      (romacs-agent--write-json (expand-file-name "manifest.json" dir)
                                (romacs-mcp--object "id" id "harness" "claude" "provider" "claude2" "configDir" two
                                                    "harnessSession" thread "cwd" root "title" "imported"
                                                    "hostSocket" (expand-file-name "none.sock" root)))
      (should-not (romacs-agent--conversation 'claude one thread))
      (should (eq (romacs-agent--conversation 'claude two thread) (romacs-agent-get id))))))

(ert-deftest romacs-agent-instance-refusals-and-a-failed-move ()
  (romacs-agent-instance-tests--with
    ;; Another harness is a handoff, not a move; an unknown instance, nothing.
    (should-error (romacs-agent-select session "opus" nil "codex") :type 'user-error)
    (should-error (romacs-agent-select session "opus" nil "nosuch") :type 'user-error)
    ;; A copy that fails leaves it where it was, and says so.
    (let ((errors nil))
      (cl-letf (((symbol-function 'copy-file) (lambda (&rest _) (error "Disk full")))
                ((symbol-function 'copy-directory) (lambda (&rest _) (error "Disk full"))))
        (let ((romacs-agent-event-functions (list (lambda (_s e) (when (eq (plist-get e :type) 'error) (push (plist-get e :text) errors))))))
          (romacs-agent-select session "opus" nil "claude2")))
      (should (equal (romacs-agent-provider session) "claude"))
      (should (equal (romacs-agent-config-dir session) one))
      (should (string-match-p "Not moved to claude2: Disk full" (car errors))))))

(ert-deftest romacs-agent-instance-a-usage-limit ()
  (romacs-agent-instance-tests--with
    ;; Claude Code's own words: its usage after a request, and a turn refused.
    (let ((limit (romacs-agent--decode-driver-record
                  session 'out (romacs-mcp--object "type" "rate_limit_event"
                                              "rate_limit_info" (romacs-mcp--object "status" "rejected" "rateLimitType" "seven_day"
                                                                                    "resetsAt" 4102444800 "utilization" 1))))
          (refused (romacs-agent--decode-driver-record
                    session 'out (romacs-mcp--object "type" "result" "is_error" t "api_error" "usage_limit_reached"
                                                "result" "You've hit your weekly limit"))))
      (should (eq (plist-get (car limit) :status) 'rejected))
      (should (plist-get (cl-find 'done refused :key (lambda (event) (plist-get event :type))) :limit))
      (romacs-agent--deliver-record-events session limit 8 100.0)
      (romacs-agent--deliver-record-events session refused 9 101.0))
    ;; An older report replayed does not undo it.
    (romacs-agent--raise session (list :type 'rate-limit :time 50.0 :windows (list (romacs-agent-usage-window "seven_day" 0.1 nil))))
    (should-not (romacs-agent-room "claude"))
    (should (romacs-agent-room "claude2"))
    ;; Where it could go on: its harness's instances first.
    (should (equal (mapcar (lambda (a) (plist-get a :provider)) (romacs-agent-alternatives session)) '("claude2" "codex")))
    (let ((record (romacs-agent-tools--task (romacs-agent-summary (romacs-agent-id session)))))
      (should (equal (gethash "provider" (gethash "limit" record)) "claude"))
      (should (eq (gethash "lossless" (aref (gethash "alternatives" (gethash "limit" record)) 0)) t)))
    (let ((wake (romacs-agent-tools--wake-text (romacs-agent-summary (romacs-agent-id session)) (list 9 (romacs-agent-reply session) t))))
      (should (string-match-p "Usage limit on claude" wake))
      (should (string-match-p "claude2 (the same conversation moves), codex (a handoff on a brief)" wake))
      ;; Still one wake, read back whole.
      (should (romacs-agent-tools--wake-parse wake)))))

(ert-deftest romacs-agent-instance-a-failed-compaction-ends-at-the-limit ()
  ;; A /compact refused at the limit: Claude Code's turn end says no API
  ;; error, only its account's report did.  An overage refused alone is no
  ;; instance's limit.
  (romacs-agent-instance-tests--with
    (cl-flet ((turn (session window)
                (dolist (line (list (romacs-mcp--object "type" "rate_limit_event"
                                                        "rate_limit_info" (romacs-mcp--object "status" "rejected" "rateLimitType" window
                                                                                              "resetsAt" 4102444800 "utilization" 1))
                                    (romacs-mcp--object "type" "system" "subtype" "status" "status" :null
                                                        "compact_result" "failed" "compact_error" "You've hit your weekly limit")))
                  (dolist (event (romacs-agent--decode-driver-record session 'out line))
                    (romacs-agent--raise session event)))
                (car (last (romacs-agent--decode-driver-record
                            session 'out (romacs-mcp--object "type" "result" "is_error" :false
                                                        "result" "Error during compaction: You've hit your weekly limit"))))))
      (let ((done (turn session "seven_day")))
        (should (eq (plist-get done :type) 'done))
        (should (eq (plist-get done :limit) t)))
      ;; Its refusal ends with its turn.
      (dolist (event (romacs-agent--decode-driver-record
                      session 'out (romacs-mcp--object "type" "result" "is_error" :false "result" "")))
        (romacs-agent--raise session event))
      (should-not (plist-get (car (last (romacs-agent--decode-driver-record
                                         session 'out (romacs-mcp--object "type" "result" "is_error" :false "result" "")))) :limit))
      (should-not (plist-get (turn session "seven_day_overage_included") :limit))
      ;; Another error decides: a refusal is no usage limit then.
      (turn session "seven_day")
      (should-not (plist-get (car (last (romacs-agent--decode-driver-record
                                         session 'out (romacs-mcp--object "type" "result" "is_error" t
                                                                     "api_error" "authentication_failed" "result" ""))))
                             :limit))
      ;; A refusal reported between turns is not the next turn's.
      (dolist (event (romacs-agent--decode-driver-record
                      session 'out (romacs-mcp--object "type" "rate_limit_event"
                                                  "rate_limit_info" (romacs-mcp--object "status" "rejected" "rateLimitType" "seven_day"))))
        (romacs-agent--raise session event))
      (dolist (event (romacs-agent--decode-driver-record
                      session 'in (romacs-mcp--object "type" "user" "message" (romacs-mcp--object "role" "user" "content" "go on"))))
        (romacs-agent--raise session event))
      (should-not (plist-get (car (last (romacs-agent--decode-driver-record
                                         session 'out (romacs-mcp--object "type" "result" "is_error" :false "result" "done"))))
                             :limit)))))

(ert-deftest romacs-agent-instance-a-model-limit ()
  ;; A model that needs usage credits the account has spent: its overage
  ;; window is refused, the instance still runs its other models.
  (romacs-agent-instance-tests--with
    (setf (romacs-agent-model session) "fable")
    (let ((overage (romacs-agent--decode-driver-record
                    session 'out (romacs-mcp--object "type" "rate_limit_event"
                                                "rate_limit_info" (romacs-mcp--object "status" "rejected"
                                                                                      "rateLimitType" "seven_day_overage_included"
                                                                                      "resetsAt" 4102444800))))
          (refused (romacs-agent--decode-driver-record
                    session 'out (romacs-mcp--object "type" "result" "is_error" t "api_error" "model_requires_usage_credits"
                                                "result" "This model needs usage credits"))))
      (should (eq (plist-get (cl-find 'done refused :key (lambda (event) (plist-get event :type))) :limit) 'model))
      (romacs-agent--deliver-record-events session overage 8 100.0)
      (romacs-agent--deliver-record-events session refused 9 101.0))
    (should (romacs-agent-room "claude"))
    (should (equal (plist-get (romacs-agent-limited session) :model) "fable"))
    (should (equal (gethash "model" (gethash "limit" (romacs-agent-tools--task (romacs-agent-summary (romacs-agent-id session))))) "fable"))
    (let ((wake (romacs-agent-tools--wake-text (romacs-agent-summary (romacs-agent-id session)) (list 9 (romacs-agent-reply session) t))))
      (should (string-match-p "Usage limit for fable on claude" wake))
      (should (string-match-p "romacs_task_switch with taskId and model goes on in place" wake))
      (should (string-match-p "or with provider (claude2) on fable; codex take a handoff on a brief" wake))
      (should (romacs-agent-tools--wake-parse wake)))))

(ert-deftest romacs-agent-instance-codex-limits ()
  (romacs-agent-instance-tests--with
    (let ((codex (romacs-agent--make :id "c" :harness 'codex :provider "codex")))
      (cl-flet ((event (limits)
                  (car (romacs-agent--decode-driver-record
                        codex 'out (romacs-mcp--object "method" "account/rateLimits/updated"
                                                      "params" (romacs-mcp--object "rateLimits" limits))))))
        (cl-flet ((summary (limits)
                    (romacs-agent-usage-summary (romacs-agent-usage-apply nil (event limits) 1.0) 0)))
          ;; Each window by its length: a spent weekly one under a light
          ;; primary binds.
          (let ((event (event (romacs-mcp--object "primary" (romacs-mcp--object "usedPercent" 20 "resetsAt" 100)
                                                 "secondary" (romacs-mcp--object "usedPercent" 100 "resetsAt" 200
                                                                                 "windowDurationMins" 10080)
                                                 "planType" "plus"))))
            (should (equal (mapcar #'car (plist-get event :windows)) '("five_hour" "seven_day")))
            (should (equal (plist-get event :plan) "plus"))
            (should (eq (plist-get (summary (romacs-mcp--object "primary" (romacs-mcp--object "usedPercent" 20 "resetsAt" 100)
                                                               "secondary" (romacs-mcp--object "usedPercent" 100 "resetsAt" 200)))
                                   :status)
                        'rejected)))
          ;; Both spent: no room until the later of them resets.
          (should (= (plist-get (summary (romacs-mcp--object "primary" (romacs-mcp--object "usedPercent" 100 "resetsAt" 1000)
                                                             "secondary" (romacs-mcp--object "usedPercent" 100 "resetsAt" 3000)))
                                :resets)
                     3000))
          ;; A model's own limit is no window of the account's.
          (should-not (event (romacs-mcp--object "limitId" "codex_other"
                                                 "primary" (romacs-mcp--object "usedPercent" 100 "resetsAt" 1000)))))
        ;; A turn refused at the limit, in Codex's own words.
        (should (plist-get (romacs-agent--codex-done
                            (romacs-mcp--object "status" "failed"
                                                "error" (romacs-mcp--object "message" "You've hit your usage limit"
                                                                            "codexErrorInfo" "usageLimitExceeded"))
                            nil nil)
                           :limit))))))

(ert-deftest romacs-agent-instance-on-limit-moves-a-lane ()
  (romacs-agent-instance-tests--with
    (let ((romacs-agent-switch-on-limit 'lossless) (sent nil) (waits nil))
      (cl-letf (((symbol-function 'romacs-agent--enqueue-first)
                 (lambda (_s item &optional done) (push (car item) sent) (when done (funcall done '(ok t)))))
                ((symbol-function 'run-at-time)
                 (lambda (delay _repeat function &rest args)
                   (when (eq function #'romacs-agent-tools--hand-over) (push (cons delay (cons function args)) waits)))))
        (cl-flet ((waited () (let ((wait (pop waits)))
                               (should (equal (car wait) romacs-agent-switch-delay))
                               (apply (cadr wait) (cddr wait)))))
        ;; Replayed, not live: nothing moves.
        (setf (romacs-agent-caught-up session) nil)
        (romacs-agent--raise session (list :type 'done :error t :limit t :text "old limit" :seq 5))
        (should (equal (romacs-agent-provider session) "claude"))
        (setf (romacs-agent-caught-up session) t)
        (romacs-agent--raise session (list :type 'rate-limit :status 'rejected :window "five_hour" :time 1.0
                                                   :windows (list (romacs-agent-usage-window "five_hour" 1.0 (+ (float-time) 600)))))
        (romacs-agent--raise session (list :type 'done :error t :limit t :text "You've hit your weekly limit" :seq 9))
        ;; While it waits nothing goes to its harness.
        (should (eql (plist-get (romacs-agent-limited session) :moving) 9))
        ;; One wait for one limit: a second report of it starts none.
        (romacs-agent--raise session (list :type 'done :error t :limit t :text "again" :seq 9))
        (should (= (length waits) 1))
        (should (eql (plist-get (romacs-agent-limited session) :moving) 9))
        ;; Nothing moves before the wait ends.
        (should (equal (romacs-agent-provider session) "claude"))
        (waited)
        ;; Moved, the move journaled with why, told to go on, and its parent not woken for it.
        (should (equal (romacs-agent-provider session) "claude2"))
        (should (string-match-p "\"type\":\"handoff\",\"from\":\"claude\",\"to\":\"claude2\",\"why\":\"usage limit\""
                                (mapconcat #'romacs-agent--json (romacs-agent--journal-records session) "
")))
        (should (string-match-p "stopped at claude's usage limit; you now run on claude2" (car sent)))
        (should (= (length sent) 1))
        (should-not (romacs-agent-limited session))
        (should-not (romacs-agent-tools--wanted-p session 9))
        ;; One that cannot move wakes its parent with its end, as without the option.
        (let ((parent (romacs-agent--make :id "lead" :harness 'claude :state 'running)))
          (puthash "lead" parent romacs-agent--sessions)
          (setq sent nil)
          (cl-letf (((symbol-function 'copy-file) (lambda (&rest _) (error "Disk full")))
                    ((symbol-function 'copy-directory) (lambda (&rest _) (error "Disk full"))))
            ;; Now claude2 is spent, and claude has room again.
            (romacs-agent--raise session (list :type 'rate-limit :status 'rejected :window "five_hour" :time 2.0
                                                     :windows (list (romacs-agent-usage-window "five_hour" 1.0 (+ (float-time) 600)))))
            (puthash "claude" (list :status 'allowed :time 3.0) romacs-agent--room)
            (romacs-agent--raise session (list :type 'done :error t :limit t :text "limit again" :seq 12))
            (waited))
          (should (equal (romacs-agent-provider session) "claude2"))
          (should-not sent)
          (should (romacs-agent-tools--wanted-p session 12))
          (should (gethash "lead" romacs-agent-tools--pending))
          ;; Every account spent: it stays, says when the first resets, and its parent has the end.
          (clrhash romacs-agent-tools--pending)
          (puthash "claude" (list :status 'rejected :resets (+ (float-time) 600) :time 4.0) romacs-agent--room)
          (romacs-agent--raise session (list :type 'done :error t :limit t :text "spent" :seq 20))
          (should-not waits)
          (should (string-match-p "\"from\":\"claude2\",\"to\":null,\"why\":\"every claude account is at its limit\",\"resets\":[0-9]"
                                  (mapconcat #'romacs-agent--json (romacs-agent--journal-records session) "
")))))))))

(ert-deftest romacs-agent-instance-the-tool ()
  (romacs-agent-instance-tests--with
    (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () "lead")))
      (setf (romacs-agent-state session) 'running)
      ;; A running task: armed, in effect once its turn ends.
      (let ((record (romacs-agent-tools--switch (romacs-mcp--object "taskId" romacs-agent-instance-tests--id
                                                                    "provider" "claude2" "next" "go on"))))
        (should (equal (plist-get (romacs-agent-pending-selection session) :provider) "claude2"))
        (should (string-match-p "moves once its running turn ends" (gethash "next" record)))
        (should (equal (cdr (car told)) "go on")))
      ;; A model alone: in place, on its own instance, a harness switch
      ;; waiting replaced.
      (puthash session (list :switch "codex" "c" nil nil nil) romacs-agent-renew--wanted)
      (let ((record (romacs-agent-tools--switch (romacs-mcp--object "taskId" romacs-agent-instance-tests--id
                                                                    "model" "sonnet"))))
        (should (equal (plist-get (romacs-agent-pending-selection session) :model) "sonnet"))
        (should (equal (plist-get (romacs-agent-pending-selection session) :provider) "claude"))
        (should-not (romacs-agent-renew-pending-switch session))
        (should (string-match-p "changes once its running turn ends" (gethash "next" record))))
      ;; Another session's task: refused.
      (cl-letf (((symbol-function 'romacs-agent-tools--caller) (lambda () "other")))
        (should-error (romacs-agent-tools--switch (romacs-mcp--object "taskId" romacs-agent-instance-tests--id "provider" "claude2"))
                      :type 'user-error)))))

(defun romacs-agent-instance-tests--refuse (session seq &optional account)
  "End SESSION's turn at SEQ with a refusal, ACCOUNT for a general Claude limit."
  (let ((out (pcase (romacs-agent-harness session)
               ('claude (romacs-mcp--object "type" "result" "is_error" t "api_error"
                                            (if account "usage_limit_reached" "model_requires_usage_credits")
                                            "result" "Needs credits"))
               ('codex (romacs-mcp--object
                        "method" "turn/completed" "params"
                        (romacs-mcp--object "turn" (romacs-mcp--object
                                                    "id" (number-to-string seq) "status" "failed" "error"
                                                    (romacs-mcp--object "message" "limited"
                                                                        "codexErrorInfo" "usageLimitExceeded")))))
               ('agy (romacs-mcp--object "jsonrpc" "2.0" "id" "session/prompt:1"
                                         "result" (romacs-mcp--object "stopReason" "refusal"))))))
    (dolist (event (romacs-agent--decode-driver-record session 'out out))
      (romacs-agent--raise session (append (list :seq seq) event)))
    (should (eql seq (romacs-agent-done-seq session)))
    (should (romacs-agent-limited session))))

(defun romacs-agent-instance-tests--chain (harness count)
  "Try COUNT accounts on HARNESS, reloading after a move."
  (romacs-agent-instance-tests--with
    (let* ((name (symbol-name harness))
           (names (list name (concat name "2") (concat name "3")))
           (romacs-agent-providers (cl-mapcar #'cons (take count names) (list one two codex-home)))
           (romacs-agent-room-check-interval nil)
           (romacs-agent--held-notes (make-hash-table :test #'equal))
           (romacs-agent-tools--scheduled (make-hash-table :test #'equal))
           (romacs-agent-tools--resumes (make-hash-table :test #'eq))
           (seq 5) sent)
      (setf (romacs-agent-harness session) harness (romacs-agent-provider session) name
            (romacs-agent-model session) "fable" (romacs-agent-state session) 'idle)
      (puthash "lead" (romacs-agent--make :id "lead" :state 'running) romacs-agent--sessions)
      (cl-letf (((symbol-function 'romacs-agent--enqueue-first)
                 (lambda (_s item &optional done) (push item sent) (when done (funcall done '(ok t))))))
        (cl-loop for expected in names for i below count do
          (should (equal (romacs-agent-provider session) expected))
          (romacs-agent-instance-tests--refuse session seq)
          (romacs-agent-tools--wake session)
          (when (< (1+ i) count)
            (should (romacs-agent-tools--moving-p session))
            (romacs-agent-tools--hand-over session seq)
            (should (equal (romacs-agent-item-own (pop sent)) romacs-agent--limit-continue))
            (should-not (gethash "lead" romacs-agent-tools--pending))
            (romacs-agent--manifest session nil)
            (setq session (romacs-agent--of-manifest (romacs-agent-dir session) (romacs-agent--manifest-of session)))
            (puthash (romacs-agent-id session) session romacs-agent--sessions)
            (setf (romacs-agent-caught-up session) t (romacs-agent-model session) "fable")
            (romacs-agent--raise session (list :type 'input :own romacs-agent--limit-continue :seq (cl-incf seq)))
            (cl-incf seq)))
        (should-not (romacs-agent-tools--moving-p session))
        (should (gethash "lead" romacs-agent-tools--pending))
        (should-not (romacs-agent-resume-time session))
        (romacs-agent--raise session (list :type 'input :seq (cl-incf seq) :text "new work"))
        (romacs-agent-instance-tests--refuse session (cl-incf seq))
        (should (eq (and (romacs-agent-tools--moving-p session) t) (> count 1)))))))

(ert-deftest romacs-agent-instance-refusal-chain ()
  (dolist (harness '(claude codex agy))
    (dolist (count '(1 2 3)) (romacs-agent-instance-tests--chain harness count))))

(ert-deftest romacs-agent-instance-reset-reopens-only-spent-accounts ()
  (romacs-agent-instance-tests--with
    (let ((romacs-agent-tools--resumes (make-hash-table :test #'eq))
          (romacs-agent-providers (list (cons "claude" one) (cons "claude3" codex-home) (cons "claude2" two)))
          sent)
      (setf (romacs-agent-limited session) '(:provider "claude" :spent ("claude2"))
            (romacs-agent-own-turn session) romacs-agent--limit-continue
            (romacs-agent-done-seq session) 9)
      (romacs-agent--write-json (romacs-agent--limit-file session) (romacs-mcp--object "claude2" t "claude3" t))
      (cl-letf (((symbol-function 'romacs-agent--enqueue-first)
                 (lambda (_s item &optional done) (push item sent) (when done (funcall done '(ok t))))))
        (romacs-agent-tools--arm-resume session 1)
        (romacs-agent-tools--resume session 1)
        (should (equal (romacs-agent-provider session) "claude2"))
        (should (equal (romacs-agent-item-own (car sent)) romacs-agent--limit-continue))
        (should-not (file-exists-p (romacs-agent--limit-file session)))))))

(ert-deftest romacs-agent-instance-model-reset ()
  (romacs-agent-instance-tests--with
    (let ((romacs-agent-providers (list (cons "claude" one)))
          (romacs-agent-room-check-interval nil)
          (romacs-agent-tools--resumes (make-hash-table :test #'eq)))
      (setf (romacs-agent-model session) "claude-fable-5-2")
      (romacs-agent-note-room
       "claude" (list :time 1.0 :snapshot t
                      :windows (list (romacs-agent-usage-window "five_hour" 0.1 4000000000)
                                     (romacs-agent-usage-window "weekly" 1.0 4100000000 :scope "Fable"))))
      (romacs-agent-instance-tests--refuse session 9)
      (should (= (romacs-agent-resume-time session) (+ 4100000000 romacs-agent-resume-margin))))))

(ert-deftest romacs-agent-instance-sleep-resumes ()
  (dolist (harness '(claude codex agy))
    (dolist (stop '(reaped t))
      (romacs-agent-instance-tests--with
        (let* ((name (symbol-name harness))
               (romacs-agent-providers (list (cons name one) (cons (concat name "2") two)))
               (romacs-agent-tools--resumes (make-hash-table :test #'eq))
               (romacs-agent-room-check-interval nil) resumed)
          (setf (romacs-agent-provider session) name (romacs-agent-harness session) harness
                (romacs-agent-limited session) (list :provider name) (romacs-agent-done-seq session) 9)
          (romacs-agent--set-stopped session stop)
          (cl-letf (((symbol-function 'cancel-timer) #'ignore)
                    ((symbol-function 'romacs-agent--continue) #'identity)
                    ((symbol-function 'romacs-agent--admit) (lambda (&rest _) (push 'own resumed)))
                    ((symbol-function 'romacs-agent-move-on) (lambda (&rest _) (push 'move resumed))))
            (romacs-agent-tools--arm-resume session 1)
            (romacs-agent-tools--resume session 1)
            (should (equal resumed (and (eq stop 'reaped) '(own))))
            (romacs-agent-note-room name (list :windows (list (romacs-agent-usage-window "five_hour" 1.0 4100000000))))
            (romacs-agent-tools--arm-resume session 2)
            (romacs-agent-tools--room-back (concat name "2"))
            (should (equal resumed (and (eq stop 'reaped) '(move own))))))))))

(defmacro romacs-agent-instance-tests--each-harness (&rest body)
  "Exercise BODY for each harness with a pair of accounts."
  (declare (indent 0))
  `(dolist (harness '(claude codex agy))
     (romacs-agent-instance-tests--with
       (let* ((name (symbol-name harness))
              (romacs-agent-providers (list (cons name one) (cons (concat name "2") two))))
         (setf (romacs-agent-harness session) harness (romacs-agent-provider session) name)
         (romacs-agent--manifest session nil)
         ,@body))))

(ert-deftest romacs-agent-instance-sleep-restores-only-the-refused-turn ()
  (romacs-agent-instance-tests--each-harness
    (let ((romacs-agent-tools--resumes (make-hash-table :test #'eq)))
      (setf (romacs-agent-done-seq session) 9 (romacs-agent-limited session) (list :provider name :model "fable"))
      (romacs-agent--set-stopped session 'reaped)
      (romacs-agent-tools--keep-resume session 4100000000)
      (dolist (case `((9 ,name 8 t) (10 ,name 8 nil) (9 ,(concat name "2") 8 nil) (9 ,name 10 nil)))
        (let* ((manifest (romacs-agent--manifest-of session))
               (cold (romacs-agent--of-manifest (romacs-agent-dir session) manifest)))
          (setf (romacs-agent-provider cold) (nth 1 case))
          (romacs-agent--apply-status cold (romacs-mcp--object "doneSeq" (car case)))
          (romacs-agent--write-json (expand-file-name "status.json" (romacs-agent-dir cold))
                                    (romacs-mcp--object "turnSeq" (nth 2 case) "doneSeq" (car case)))
          (romacs-agent-tools--rearm-resume cold manifest)
          (should (equal (and (romacs-agent-limited cold) t) (nth 3 case))))))))

(ert-deftest romacs-agent-instance-stop-vetoes-delayed-retry ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-instance-tests--with
      (let* ((name (symbol-name harness))
             (romacs-agent-providers (list (cons name one) (cons (concat name "2") two)))
             (romacs-agent-room-check-interval nil))
        (setf (romacs-agent-provider session) name (romacs-agent-harness session) harness)
        (romacs-agent-instance-tests--refuse session 9)
        (should (romacs-agent-tools--moving-p session))
        (romacs-agent--set-stopped session t)
        (romacs-agent-tools--hand-over session 9)
        (should-not (romacs-agent-tools--moving-p session))
        (should-not (romacs-agent-queue session))
        (should (equal (romacs-agent-provider session) name))))))

(ert-deftest romacs-agent-instance-stop-vetoes-pending-restart ()
  (romacs-agent-instance-tests--each-harness
    (let ((romacs-agent--resume-function (lambda (&rest _) (ert-fail "Resumed after Stop"))))
      (setf (romacs-agent-limited session) (list :provider name :moving 9)
            (romacs-agent-pending-selection session) (list :state 'restarting :provider (concat name "2") :stopped t))
      (romacs-agent--set-stopped session t)
      (cl-letf (((symbol-function 'romacs-agent--relaunch-gone-p) #'always))
        (romacs-agent--restarted session))
      (should-not (romacs-agent-pending-selection session))
      (should-not (romacs-agent-tools--moving-p session))
      (should-not (romacs-agent-queue session))
      (should (equal (romacs-agent-provider session) name)))))

(ert-deftest romacs-agent-instance-agy-requires-relevant-room ()
  (dolist (model '("claude" "gpt-5" "gemini"))
    (romacs-agent-instance-tests--with
      (let ((romacs-agent-providers (list (cons "agy" one)))
            (romacs-agent-tools--resumes (make-hash-table :test #'eq))
            (romacs-agent-room-check-interval nil) resumed)
        (setf (romacs-agent-provider session) "agy" (romacs-agent-harness session) 'agy
              (romacs-agent-model session) model)
        (cl-letf (((symbol-function 'cancel-timer) #'ignore)
                  ((symbol-function 'romacs-agent--continue) #'identity)
                  ((symbol-function 'romacs-agent--admit) (lambda (&rest _) (push model resumed))))
          (romacs-agent-note-room "agy" (append '(:time 1) (romacs-agent--agy-rate-limit-event '(:resets 4100000000) nil)))
          (romacs-agent-instance-tests--refuse session 9)
          (let ((wait (romacs-agent-resume-time session)))
            (should wait)
            (cl-flet ((poll (time used)
                        (romacs-agent-note-room
                         "agy" (list :time time :snapshot t
                                     :windows (list (romacs-agent-usage-window "g5" 0.1 nil)
                                                    (romacs-agent-usage-window "c5" used nil :scope "Claude & GPT"))))))
              (poll 2 1.0)
              (should (romacs-agent-room "agy"))
              (unless (equal model "gemini")
                (should-not resumed)
                (should (equal wait (romacs-agent-resume-time session)))
                (should (romacs-agent--room-spent-instances))
                (poll 3 0.4))
              (should (equal resumed (list model)))
              (should-not (romacs-agent-resume-time session)))))))))

(ert-deftest romacs-agent-instance-stalled-move-releases-parent ()
  (dolist (state '(armed restarting retargeted))
    (romacs-agent-instance-tests--each-harness
      (let* ((romacs-agent-room-check-interval nil) timers late (wakes 0) (starts 0)
             (romacs-agent--resume-function (lambda (&rest _) (cl-incf starts))))
        (cl-letf (((symbol-function 'romacs-agent-tools--hand-on) (lambda (_) (cl-incf wakes)))
                  ((symbol-function 'romacs-agent--selection-attachment) (lambda (_) 'attached))
                  ((symbol-function 'romacs-agent--stop-then) (lambda (_ then) (setq late then)))
                  ((symbol-function 'run-at-time)
                   (lambda (_ _ fn &rest args) (when (eq fn #'romacs-agent-tools--hand-over) (push args timers)))))
          (romacs-agent-instance-tests--refuse session 9)
          (apply #'romacs-agent-tools--hand-over (pop timers))
          (should late)
          (should timers)
          (pcase state
            ('armed (setf (plist-get (romacs-agent-pending-selection session) :state) 'armed))
            ('retargeted (romacs-agent-select session "sonnet" nil name)))
          (setf (plist-get (romacs-agent-limited session) :moving-since) 0)
          (apply #'romacs-agent-tools--hand-over (pop timers))
          (should-not (romacs-agent-tools--moving-p session))
          (should (= wakes 1))
          (if (eq state 'retargeted)
              (should (equal (plist-get (romacs-agent-pending-selection session) :model) "sonnet"))
            (if (eq state 'armed)
                (should-not (romacs-agent-pending-selection session))
              (should (equal (plist-get (romacs-agent-pending-selection session) :provider) name)))
            (should (zerop starts))
            (funcall late)
            (should (= starts (if (eq state 'armed) 0 1)))
            (should (equal (romacs-agent-provider session) name))
            (should-not (romacs-agent-queue session))
            (should (= wakes 1))))))))

(ert-deftest romacs-agent-instance-reset-during-continuation ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-instance-tests--with
      (let* ((name (symbol-name harness)) (other (concat name "2"))
             (romacs-agent-providers (list (cons name one) (cons other two)))
             (romacs-agent-tools--resumes (make-hash-table :test #'eq))
             (romacs-agent-room-check-interval nil) (now (float-time)) (real (symbol-function 'float-time)))
        (setf (romacs-agent-harness session) harness (romacs-agent-provider session) name)
        (cl-letf (((symbol-function 'float-time) (lambda (&optional x) (if x (funcall real x) now)))
                  ((symbol-function 'romacs-agent--enqueue-first) #'ignore))
          (romacs-agent-note-room name (list :windows (list (romacs-agent-usage-window "five" 1.0 (+ now 100)))))
          (romacs-agent-instance-tests--refuse session 9)
          (romacs-agent-tools--hand-over session 9)
          (should (equal (romacs-agent-provider session) other))
          (romacs-agent--raise session (list :type 'input :own romacs-agent--limit-continue :seq 10))
          (cl-incf now 7200)
          (romacs-agent-note-room other (list :windows (list (romacs-agent-usage-window "five" 1.0 (+ now 10800)))))
          (romacs-agent-instance-tests--refuse session 11)
          (should (romacs-agent-tools--moving-p session))
          (should-not (romacs-agent-resume-time session))
          (should (equal (romacs-agent-move-on session) name)))))))

(ert-deftest romacs-agent-instance-account-refusal-below-full ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-instance-tests--with
      (let* ((name (symbol-name harness)) (romacs-agent-providers (list (cons name one)))
             (romacs-agent-room-check-interval nil)
             (romacs-agent-tools--resumes (make-hash-table :test #'eq)))
        (setf (romacs-agent-harness session) harness (romacs-agent-provider session) name)
        (romacs-agent-note-room name (list :windows (list (romacs-agent-usage-window "five" 0.97 4100000000))))
        (romacs-agent-instance-tests--refuse session 9 t)
        (should (equal (romacs-agent-resume-time session) (+ 4100000000 romacs-agent-resume-margin)))
        (should-not (romacs-agent--next-account session t))
        (should (equal (plist-get (romacs-agent-limited session) :spent) (list name)))))))

(ert-deftest romacs-agent-instance-refusal-without-reset-is-explained ()
  (romacs-agent-instance-tests--with
    (let ((romacs-agent-providers (list (cons "claude" one))) note)
      (cl-letf (((symbol-function 'romacs-agent--note) (lambda (_ object) (setq note object))))
        (romacs-agent-instance-tests--refuse session 9 t)
        (should-not (romacs-agent-resume-time session))
        (should (eq (romacs-agent-ui--state-key session) 'limited))
        (should (string-match-p "reset time unknown" (gethash "why" note)))))))

(ert-deftest romacs-agent-instance-repeated-limit-keeps-recovery ()
  (dolist (key '(:moving-to :spent))
    (let* ((waiting (list key '("claude2")))
           (before (list :turns 1 :provider "claude" :limited waiting))
           (after (romacs-agent--completed-turn before '(:limit t :seq 10) nil)))
      (should (equal (plist-get (plist-get after :limited) key) '("claude2")))))
  (romacs-agent-instance-tests--each-harness
    (setf (romacs-agent-limited session) (list :provider name :spent (list name)))
    (romacs-agent--raise session '(:type input :seq 11 :text "new work"))
    (should (equal (romacs-agent--next-account session) (concat name "2")))))

(defun romacs-agent-instance-tests--stop-switch (session auto close-first message)
  "Stop SESSION mid-switch, varying AUTO, CLOSE-FIRST and MESSAGE timing."
  (let* ((romacs-agent-switch-on-limit (and auto 'lossless))
         (romacs-agent--held-notes (make-hash-table :test #'equal))
         (romacs-agent-tools--scheduled (make-hash-table :test #'equal))
         (starts 0) late sent
         (romacs-agent--resume-function
          (lambda (s &rest _)
            (cl-incf starts)
            (romacs-agent--set-stopped s nil)
            (setf (romacs-agent-state s) 'idle)
            (romacs-agent--settle (romacs-agent-test-attach s t)))))
    (setf (romacs-agent-state session) 'idle
          (romacs-agent-host-socket session) (expand-file-name "no.sock" (romacs-agent-dir session)))
    (romacs-agent-test-attach session t)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--stop-then) (lambda (_ then) (setq late then)))
                  ((symbol-function 'romacs-agent--stop-harness) #'ignore)
                  ((symbol-function 'romacs-agent--ensure-host) #'ignore)
                  ((symbol-function 'romacs-agent--write) (lambda (_ item &rest _args)
                                                           (push (romacs-agent-item-text item) sent))))
          (romacs-agent-instance-tests--refuse session 9)
          (if auto (romacs-agent-tools--hand-over session 9)
            (romacs-agent-select session "opus" nil (concat (romacs-agent-provider session) "2")))
          (should late)
          (when (eq message 'before) (romacs-agent-send session "words" nil nil nil nil t))
          (romacs-agent-stop session)
          (when (eq message 'after) (romacs-agent-send session "words" nil nil nil nil t))
          (unless close-first (funcall late))
          (should-not sent)
          (delete-process (romacs-agent-connection session))
          (romacs-agent--connection-closed session)
          (when close-first (funcall late))
          (romacs-agent-tools--hand-over session 9)
          (should (equal sent (and message '("words"))))
          (should (= starts (if message 1 0)))
          (should-not (romacs-agent-queue session))
          (unless message (should (romacs-agent-stopped session))))
      (when (process-live-p (romacs-agent-connection session)) (delete-process (romacs-agent-connection session))))))

(ert-deftest romacs-agent-instance-stop-resumes-only-queued-message ()
  (dolist (auto '(t nil))
    (dolist (close-first '(t nil))
      (dolist (message '(before after nil))
        (romacs-agent-instance-tests--each-harness
          (romacs-agent-instance-tests--stop-switch session auto close-first message))))))

(defun romacs-agent-instance-tests--check-limit-end (session end)
  "SESSION still owes END to its parent, even after reloading receipts."
  (should (equal (romacs-agent-ends session) (list end)))
  (should (romacs-agent-tools--wanted-p session (car end)))
  (should-not (file-exists-p (expand-file-name "answered" (romacs-agent-dir session))))
  (remhash (romacs-agent-id session) romacs-agent-tools--answered)
  (should (romacs-agent-tools--wanted-p session (car end)))
  (should (equal (gethash "lead" romacs-agent-tools--pending) (list (cons session end))))
  (let ((parent (gethash "lead" romacs-agent--sessions)) sent)
    (cl-letf (((symbol-function 'romacs-agent-tools--deliver)
               (lambda (to text delivered &rest _)
                 (should (eq to parent))
                 (push text sent)
                 (funcall delivered))))
      (romacs-agent-tools--flush parent)
      ;; A fresh reader must see delivery, even without the in-memory handoff.
      (remhash session romacs-agent-tools--woken-seqs)
      (remhash session romacs-agent-tools--handed)
      (should (= (romacs-agent-tools--woken session) (car end)))
      (romacs-agent-tools--wake session)
      (romacs-agent-tools--flush parent))
    (should (= (length sent) 1))
    (should (string-match-p (cadr end) (car sent)))))

(defun romacs-agent-instance-tests--stop-at-wait (session wait)
  "Run the timers that could fall in WAIT before stopping SESSION."
  (when (eq wait 'romacs-mcp-private-temporary)
    (romacs-agent-tools--hand-over session 9))
  (romacs-agent-tools--wake session)
  (should-not (gethash "lead" romacs-agent-tools--pending))
  (should (romacs-agent-tools--wanted-p session 9))
  (romacs-agent-stop session))

(ert-deftest romacs-agent-instance-stop-during-move-commit ()
  (dolist (message '(nil t))
    (dolist (wait '(directory-files romacs-mcp-private-temporary romacs-agent--enqueue-kept))
      (romacs-agent-instance-tests--each-harness
        (when (or (eq harness 'claude) (not (eq wait 'directory-files)))
          (let* ((original (symbol-function wait))
                 (target (concat name "2"))
                 (end (list 9 "stopped at the limit" t))
                 (romacs-agent--held-notes (make-hash-table :test #'equal))
                 (romacs-agent-tools--scheduled (make-hash-table :test #'equal))
                 stopped starts
                 (romacs-agent--resume-function
                  (lambda (s &rest _)
                    (push (mapcar #'romacs-agent-item-text (romacs-agent-queue s)) starts)
                    (romacs-agent--set-stopped s nil)
                    (romacs-agent--finish-selection-resume s))))
            (puthash "lead" (romacs-agent--make :id "lead" :state 'running) romacs-agent--sessions)
            (setf (romacs-agent-ends session) (list end) (romacs-agent-done-seq session) 9
                  (romacs-agent-limited session) (list :provider name :moving 9)
                  (romacs-agent-pending-selection session) (list :state 'restarting :provider target :stopped t))
            (when message (romacs-agent-send session "words" nil nil nil nil t))
            (cl-letf (((symbol-function 'romacs-agent--stop-harness) #'ignore)
                      ((symbol-function 'romacs-agent--ensure-host) #'ignore)
                      ((symbol-function 'romacs-agent--relaunch-gone-p) #'always)
                      ((symbol-function wait)
                       (lambda (arg &rest args)
                         (prog1 (apply original arg args)
                           (when (and (not stopped)
                                      (pcase wait
                                        ('directory-files (string-prefix-p one arg))
                                        ('romacs-mcp-private-temporary (string-suffix-p "/manifest.json" arg))
                                        (_ t)))
                             (setq stopped t)
                             (romacs-agent-instance-tests--stop-at-wait session wait))))))
              (romacs-agent--restarted session))
            (should stopped)
            (should (equal (romacs-agent-provider session) target))
            (should (equal (gethash "provider" (romacs-agent--manifest-of session)) target))
            (should (equal starts (and message '(("words")))))
            (romacs-agent-instance-tests--check-limit-end session end)
            (should-not (romacs-agent-pending-selection session))
            (unless message (should (romacs-agent-stopped session)))))))))

(ert-deftest romacs-agent-instance-agy-waits-for-drop-or-reset ()
  (dolist (model '("claude-sonnet-5" "gpt-5"))
    (dolist (drop '(nil t))
      (romacs-agent-instance-tests--with
        (let ((romacs-agent-providers (list (cons "agy" one)))
              (romacs-agent-tools--resumes (make-hash-table :test #'eq))
              (romacs-agent-room-check-interval nil) (resumed 0))
          (setf (romacs-agent-provider session) "agy" (romacs-agent-harness session) 'agy
                (romacs-agent-model session) model)
          (cl-letf (((symbol-function 'cancel-timer) #'ignore)
                    ((symbol-function 'romacs-agent--continue) #'identity)
                    ((symbol-function 'romacs-agent--admit) (lambda (&rest _) (cl-incf resumed))))
            (cl-flet ((poll (time used)
                        (romacs-agent-note-room
                         "agy" (list :time time :snapshot t
                                     :windows (list (romacs-agent-usage-window "g5" 0.1 4100000000)
                                                    (romacs-agent-usage-window "c5" used 4100000000 :scope "Claude & GPT"))))))
              (poll 1 0.97)
              (romacs-agent-instance-tests--refuse session 9)
              (let ((wait (romacs-agent-resume-time session)))
                (should (= wait (+ 4100000000 romacs-agent-resume-margin)))
                (romacs-agent-instance-tests--refuse session 10)
                (dotimes (i 5) (poll (+ i 2) 0.97))
                (poll 7 0.99)
                (poll 8 0.97)
                (should (zerop resumed))
                (when drop (poll 9 0.4) (should (= resumed 1)))
                (let ((real (symbol-function 'float-time)))
                  (cl-letf (((symbol-function 'float-time) (lambda (&optional x) (if x (funcall real x) wait))))
                    (romacs-agent-tools--resume session wait)
                    (romacs-agent-tools--resume session wait)))
                (should (= resumed 1))
                (should-not (romacs-agent-resume-time session))))))))))

(provide 'romacs-agent-instance-tests)
;;; romacs-agent-instance-tests.el ends here
